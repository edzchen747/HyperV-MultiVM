<#
.SYNOPSIS
    Registers a read-only host Steam steamapps directory (e.g. Z:\Steam\steamapps)
    as a secondary Steam library without copying or redownloading game files.

.DESCRIPTION
    Steam requires write access to library folders (for libraryfolder.vdf,
    appmanifest_*.acf updates, shadercache, temp, and downloading folders).
    Because the host share (Z:\Steam\steamapps) is read-only, this script creates
    a lightweight local writable shadow library (default: C:\SteamHostLibrary) that:
      1. Symlinks every game folder from Z:\Steam\steamapps\common\*
      2. Symlinks workshop content from Z:\Steam\steamapps\workshop\content\* (if present)
      3. Copies appmanifest_*.acf (and appworkshop_*.acf) locally and clears ReadOnly
      4. Registers the local shadow library in Steam's libraryfolders.vdf files

    The script is idempotent and safe to run on every VM boot.

.PARAMETER SourceSteamApps
    Path to the read-only host steamapps directory. Default: Z:\Steam\steamapps

.PARAMETER LocalLibraryPath
    Path to the local writable Steam library wrapper. Default: C:\SteamHostLibrary

.PARAMETER LibraryLabel
    Display label for the secondary library in Steam Storage settings.

.PARAMETER WaitTimeoutSeconds
    Seconds to wait for SourceSteamApps to become available (useful at boot). Default: 30

.PARAMETER RestartSteam
    If Steam was running before the script ran, restart it automatically afterward. Default: $true
#>
[CmdletBinding()]
param(
    [string]$SourceSteamApps = "Z:\Steam\steamapps",
    [string]$LocalLibraryPath = "C:\SteamHostLibrary",
    [string]$LibraryLabel = "Host Steam Library",
    [int]$WaitTimeoutSeconds = 30,
    [bool]$RestartSteam = $true
)

$ErrorActionPreference = "Stop"

#region Helpers

function Write-Log {
    param([string]$Message, [string]$Level = "INFO")
    $ts = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
    Write-Output "[$ts] [$Level] $Message"
}

function New-CaseInsensitiveOrderedDict {
    return (New-Object System.Collections.Specialized.OrderedDictionary ([System.StringComparer]::OrdinalIgnoreCase))
}

function Read-Utf8File {
    param([string]$Path)
    return [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8)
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

function Get-SteamInstallPath {
    $regPaths = @(
        @{ Path = "HKCU:\Software\Valve\Steam"; Name = "SteamPath" },
        @{ Path = "HKLM:\SOFTWARE\WOW6432Node\Valve\Steam"; Name = "InstallPath" },
        @{ Path = "HKLM:\SOFTWARE\Valve\Steam"; Name = "InstallPath" }
    )
    foreach ($entry in $regPaths) {
        try {
            $val = (Get-ItemProperty -Path $entry.Path -Name $entry.Name -ErrorAction SilentlyContinue).($entry.Name)
            if (-not [string]::IsNullOrWhiteSpace($val)) {
                $normalized = $val.Replace("/", "\").TrimEnd("\")
                if (Test-Path -LiteralPath $normalized) {
                    return $normalized
                }
            }
        } catch {}
    }
    $fallback = "C:\Program Files (x86)\Steam"
    if (Test-Path -LiteralPath $fallback) {
        return $fallback
    }
    throw "Steam installation directory not found in registry or at '$fallback'."
}

function Escape-VdfString {
    param([string]$Value)
    return $Value.Replace("\", "\\").Replace('"', '\"')
}

function Unescape-VdfString {
    param([string]$Value)
    return $Value.Replace('\"', '"').Replace("\\", "\")
}

function Parse-Vdf {
    param([string]$Text)

    $tokens = New-Object System.Collections.Generic.List[string]
    # Skip // line comments before matching quoted strings or braces
    $regex = [regex]'//[^\r\n]*|"((?:\\.|[^"\\])*)"|([{}])'
    foreach ($m in $regex.Matches($Text)) {
        if ($m.Groups[1].Success) {
            $tokens.Add('"' + $m.Groups[1].Value + '"')
        } elseif ($m.Groups[2].Success) {
            $tokens.Add($m.Groups[2].Value)
        }
    }

    $script:vdfIdx = 0

    function Parse-VdfObject {
        $obj = New-CaseInsensitiveOrderedDict
        while ($script:vdfIdx -lt $tokens.Count) {
            $tok = $tokens[$script:vdfIdx]
            if ($tok -eq "}") {
                $script:vdfIdx++
                break
            }
            if ($tok.StartsWith('"')) {
                $key = Unescape-VdfString ($tok.Substring(1, $tok.Length - 2))
                $script:vdfIdx++
                if ($script:vdfIdx -ge $tokens.Count) { break }
                $next = $tokens[$script:vdfIdx]
                if ($next -eq "{") {
                    $script:vdfIdx++
                    $obj[$key] = Parse-VdfObject
                } elseif ($next.StartsWith('"')) {
                    $val = Unescape-VdfString ($next.Substring(1, $next.Length - 2))
                    $script:vdfIdx++
                    $obj[$key] = $val
                }
            } else {
                $script:vdfIdx++
            }
        }
        return $obj
    }

    return Parse-VdfObject
}

function ConvertTo-Vdf {
    param(
        [System.Collections.IDictionary]$Object,
        [int]$Indent = 0
    )
    $sb = New-Object System.Text.StringBuilder
    $pad = "`t" * $Indent
    foreach ($key in $Object.Keys) {
        $val = $Object[$key]
        $escapedKey = Escape-VdfString ([string]$key)
        if ($val -is [System.Collections.IDictionary]) {
            [void]$sb.AppendLine("$pad`"$escapedKey`"")
            [void]$sb.AppendLine("$pad{")
            [void]$sb.Append((ConvertTo-Vdf -Object $val -Indent ($Indent + 1)))
            [void]$sb.AppendLine("$pad}")
        } else {
            $escapedVal = Escape-VdfString ([string]$val)
            [void]$sb.AppendLine("$pad`"$escapedKey`"`t`t`"$escapedVal`"")
        }
    }
    return $sb.ToString()
}

function Ensure-Directory {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) {
        New-Item -ItemType Directory -Path $Path -Force | Out-Null
    }
}

function Remove-ReparsePoint {
    param([System.IO.FileSystemInfo]$Item)
    if ($Item.Attributes -band [System.IO.FileAttributes]::Directory) {
        [System.IO.Directory]::Delete($Item.FullName)
    } else {
        [System.IO.File]::Delete($Item.FullName)
    }
}

function Sync-DirectorySymlinks {
    param(
        [string]$SourceDir,
        [string]$TargetDir
    )
    Ensure-Directory -Path $TargetDir
    if (-not (Test-Path -LiteralPath $SourceDir)) {
        return
    }

    # Do NOT suppress errors here: a transient SMB error must abort rather than wipe local symlinks
    $sourceFolders = @(Get-ChildItem -LiteralPath $SourceDir -Directory)

    # Enumerate existing target items once (catches dangling symlinks where Test-Path returns $false in PS 5.1)
    $existingMap = @{}
    foreach ($item in @(Get-ChildItem -LiteralPath $TargetDir -Force -ErrorAction SilentlyContinue)) {
        $existingMap[$item.Name.ToLowerInvariant()] = $item
    }

    $sourceNames = @{}
    foreach ($dir in $sourceFolders) {
        $lowerName = $dir.Name.ToLowerInvariant()
        $sourceNames[$lowerName] = $true
        $linkPath = Join-Path $TargetDir $dir.Name

        if ($existingMap.ContainsKey($lowerName)) {
            $existing = $existingMap[$lowerName]
            if ($existing.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
                $currentTarget = ($existing.Target | Select-Object -First 1)
                if (($existing.Attributes -band [System.IO.FileAttributes]::Directory) -and ($currentTarget -ieq $dir.FullName)) {
                    continue
                }
                # Repoint stale, broken, or file-type symlink
                Remove-ReparsePoint -Item $existing
            } else {
                Write-Log "Skipping '$linkPath' because a real local item already exists there." "WARN"
                continue
            }
        }

        New-Item -ItemType SymbolicLink -Path $linkPath -Target $dir.FullName -Force | Out-Null
        Write-Log "Linked: $linkPath -> $($dir.FullName)"
    }

    # Remove stale symlinks that no longer exist on the host share
    foreach ($kv in $existingMap.GetEnumerator()) {
        $item = $kv.Value
        if (($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -and
            (-not $sourceNames.ContainsKey($kv.Key))) {
            Remove-ReparsePoint -Item $item
            Write-Log "Removed stale symlink: $($item.FullName)"
        }
    }
}

function Stop-SteamGracefully {
    param([string]$SteamExe)
    $procs = Get-Process -Name "steam" -ErrorAction SilentlyContinue
    if (-not $procs) {
        return $false
    }

    Write-Log "Steam is running. Shutting it down gracefully before updating libraryfolders.vdf..."
    if (Test-Path -LiteralPath $SteamExe) {
        Start-Process -FilePath $SteamExe -ArgumentList "-shutdown" -NoNewWindow -ErrorAction SilentlyContinue
    }

    $deadline = (Get-Date).AddSeconds(20)
    while ((Get-Date) -lt $deadline) {
        if (-not (Get-Process -Name "steam" -ErrorAction SilentlyContinue)) {
            Write-Log "Steam shut down cleanly."
            return $true
        }
        Start-Sleep -Milliseconds 500
    }

    Write-Log "Steam did not exit in time; terminating remaining Steam processes..." "WARN"
    Get-Process -Name "steam", "steamwebhelper" -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
    Start-Sleep -Seconds 1
    return $true
}

#endregion

# 1. Wait for source read-only share to become available
$waitEnd = (Get-Date).AddSeconds($WaitTimeoutSeconds)
while (-not (Test-Path -LiteralPath $SourceSteamApps)) {
    if ((Get-Date) -ge $waitEnd) {
        throw "Source directory '$SourceSteamApps' was not accessible after $WaitTimeoutSeconds seconds."
    }
    Write-Log "Waiting for '$SourceSteamApps' to become available..."
    Start-Sleep -Seconds 2
}
Write-Log "Found source steamapps: $SourceSteamApps"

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

# 3. Locate Steam installation
$steamPath = Get-SteamInstallPath
$steamExe = Join-Path $steamPath "steam.exe"
Write-Log "Detected Steam at: $steamPath"

# 4. Stop Steam if running (Steam overwrites libraryfolders.vdf on exit)
$wasSteamRunning = Stop-SteamGracefully -SteamExe $steamExe

# 5. Prepare local writable shadow library structure
$localSteamApps = Join-Path $LocalLibraryPath "steamapps"
Ensure-Directory -Path $LocalLibraryPath
Ensure-Directory -Path $localSteamApps
Ensure-Directory -Path (Join-Path $localSteamApps "common")
Ensure-Directory -Path (Join-Path $localSteamApps "downloading")
Ensure-Directory -Path (Join-Path $localSteamApps "temp")
Ensure-Directory -Path (Join-Path $localSteamApps "shadercache")

# 6. Create or read consistent contentid in libraryfolder.vdf
$libraryFolderVdfPath = Join-Path $LocalLibraryPath "libraryfolder.vdf"
$contentId = $null
if (Test-Path -LiteralPath $libraryFolderVdfPath) {
    $existingMeta = Parse-Vdf (Read-Utf8File -Path $libraryFolderVdfPath)
    if ($existingMeta.Contains("libraryfolder") -and
        ($existingMeta["libraryfolder"] -is [System.Collections.IDictionary]) -and
        $existingMeta["libraryfolder"].Contains("contentid")) {
        $contentId = [string]$existingMeta["libraryfolder"]["contentid"]
    }
}
if ([string]::IsNullOrWhiteSpace($contentId)) {
    # Deterministic 64-bit positive integer ID for this library
    $contentId = "5847291046281930417"
}

$libraryFolderInner = New-CaseInsensitiveOrderedDict
$libraryFolderInner["contentid"] = $contentId
$libraryFolderInner["label"]     = $LibraryLabel
$libraryFolderObj = New-CaseInsensitiveOrderedDict
$libraryFolderObj["libraryfolder"] = $libraryFolderInner
Write-Utf8NoBom -Path $libraryFolderVdfPath -Content (ConvertTo-Vdf -Object $libraryFolderObj).TrimEnd()

# 7. Symlink game directories from Z:\Steam\steamapps\common\*
Sync-DirectorySymlinks -SourceDir (Join-Path $SourceSteamApps "common") -TargetDir (Join-Path $localSteamApps "common")

# 8. Sync workshop content and manifests if present
$sourceWorkshop = Join-Path $SourceSteamApps "workshop"
if (Test-Path -LiteralPath $sourceWorkshop) {
    $localWorkshop = Join-Path $localSteamApps "workshop"
    Ensure-Directory -Path $localWorkshop
    Ensure-Directory -Path (Join-Path $localWorkshop "downloads")
    Ensure-Directory -Path (Join-Path $localWorkshop "temp")
    Sync-DirectorySymlinks -SourceDir (Join-Path $sourceWorkshop "content") -TargetDir (Join-Path $localWorkshop "content")

    $workshopAcfs = @(Get-ChildItem -LiteralPath $sourceWorkshop -Filter "appworkshop_*.acf" -File)
    $validWorkshopAcfs = @{}
    foreach ($acf in $workshopAcfs) {
        $validWorkshopAcfs[$acf.Name.ToLowerInvariant()] = $true
        $destAcf = Join-Path $localWorkshop $acf.Name
        Write-Utf8NoBom -Path $destAcf -Content (Read-Utf8File -Path $acf.FullName)
    }

    foreach ($localAcf in @(Get-ChildItem -LiteralPath $localWorkshop -Filter "appworkshop_*.acf" -File -ErrorAction SilentlyContinue)) {
        if (-not $validWorkshopAcfs.ContainsKey($localAcf.Name.ToLowerInvariant())) {
            Remove-Item -LiteralPath $localAcf.FullName -Force
            Write-Log "Removed stale workshop manifest: $($localAcf.Name)"
        }
    }
}

# 9. Copy appmanifest_*.acf files locally (writable) and collect AppIDs + sizes
$appsMap = New-CaseInsensitiveOrderedDict
# Do NOT suppress errors here: a transient SMB error must abort rather than wipe local manifests
$sourceManifests = @(Get-ChildItem -LiteralPath $SourceSteamApps -Filter "appmanifest_*.acf" -File)
$validManifestNames = @{}

$escapedSteamExe = Escape-VdfString $steamExe

foreach ($manifest in $sourceManifests) {
    $validManifestNames[$manifest.Name.ToLowerInvariant()] = $true
    $destManifest = Join-Path $localSteamApps $manifest.Name

    $raw = Read-Utf8File -Path $manifest.FullName
    # Update LauncherPath (case-insensitive) to point to this VM's Steam executable
    $updatedRaw = [regex]::Replace(
        $raw,
        '(?i)("LauncherPath"\s+")([^"]*)(")',
        ('${1}' + $escapedSteamExe.Replace('$', '$$') + '${3}')
    )
    Write-Utf8NoBom -Path $destManifest -Content $updatedRaw

    $parsed = Parse-Vdf $updatedRaw
    if ($parsed.Contains("AppState") -and ($parsed["AppState"] -is [System.Collections.IDictionary])) {
        $state = $parsed["AppState"]
        $appId = [string]$state["appid"]
        $size = if ($state.Contains("SizeOnDisk")) { [string]$state["SizeOnDisk"] } else { "0" }
        $name = if ($state.Contains("name")) { [string]$state["name"] } else { $appId }
        if (-not [string]::IsNullOrWhiteSpace($appId)) {
            $appsMap[$appId] = $size
            Write-Log "Registered manifest: $name (AppID $appId)"
        }
    }
}

# Remove stale manifests from local shadow library that no longer exist on Z:
$localManifests = @(Get-ChildItem -LiteralPath $localSteamApps -Filter "appmanifest_*.acf" -File -ErrorAction SilentlyContinue)
foreach ($lm in $localManifests) {
    if (-not $validManifestNames.ContainsKey($lm.Name.ToLowerInvariant())) {
        Remove-Item -LiteralPath $lm.FullName -Force
        Write-Log "Removed stale manifest: $($lm.Name)"
    }
}

# 10. Update Steam's libraryfolders.vdf (both config\ and steamapps\ copies)
$configVdfPath = Join-Path $steamPath "config\libraryfolders.vdf"
$steamAppsVdfPath = Join-Path $steamPath "steamapps\libraryfolders.vdf"
Ensure-Directory -Path (Split-Path -Parent $configVdfPath)
Ensure-Directory -Path (Split-Path -Parent $steamAppsVdfPath)

$vdfData = $null
if (Test-Path -LiteralPath $configVdfPath) {
    $vdfData = Parse-Vdf (Read-Utf8File -Path $configVdfPath)
} elseif (Test-Path -LiteralPath $steamAppsVdfPath) {
    $vdfData = Parse-Vdf (Read-Utf8File -Path $steamAppsVdfPath)
}

if (-not $vdfData -or
    (-not $vdfData.Contains("libraryfolders")) -or
    (-not ($vdfData["libraryfolders"] -is [System.Collections.IDictionary]))) {
    $defaultSlot0 = New-CaseInsensitiveOrderedDict
    $defaultSlot0["path"]                      = $steamPath
    $defaultSlot0["label"]                     = ""
    $defaultSlot0["contentid"]                 = "2016508123823341817"
    $defaultSlot0["totalsize"]                 = "0"
    $defaultSlot0["update_clean_bytes_tally"]  = "0"
    $defaultSlot0["time_last_update_verified"] = "0"
    $defaultSlot0["apps"]                      = New-CaseInsensitiveOrderedDict

    $defaultLibs = New-CaseInsensitiveOrderedDict
    $defaultLibs["0"] = $defaultSlot0

    $vdfData = New-CaseInsensitiveOrderedDict
    $vdfData["libraryfolders"] = $defaultLibs
}

$libraries = $vdfData["libraryfolders"]
$targetKey = $null
$maxIndex = -1
$normalizedLocalLib = $LocalLibraryPath.Replace("/", "\").TrimEnd("\")

foreach ($k in $libraries.Keys) {
    $idx = 0
    if ([int]::TryParse([string]$k, [ref]$idx) -and $idx -gt $maxIndex) {
        $maxIndex = $idx
    }
    $entry = $libraries[$k]
    if ($entry -is [System.Collections.IDictionary] -and $entry.Contains("path")) {
        $existingPath = ([string]$entry["path"]).Replace("/", "\").TrimEnd("\")
        if ($existingPath -ieq $normalizedLocalLib) {
            $targetKey = [string]$k
        }
    }
}

if (-not $targetKey) {
    $targetKey = [string]($maxIndex + 1)
}

$slotEntry = New-CaseInsensitiveOrderedDict
$slotEntry["path"]                      = $normalizedLocalLib
$slotEntry["label"]                     = $LibraryLabel
$slotEntry["contentid"]                 = $contentId
$slotEntry["totalsize"]                 = "0"
$slotEntry["update_clean_bytes_tally"]  = "0"
$slotEntry["time_last_update_verified"] = "0"
$slotEntry["apps"]                      = $appsMap
$libraries[$targetKey] = $slotEntry

$serializedVdf = (ConvertTo-Vdf -Object $vdfData).TrimEnd()
Write-Utf8NoBom -Path $configVdfPath -Content $serializedVdf
Write-Utf8NoBom -Path $steamAppsVdfPath -Content $serializedVdf
Write-Log "Updated libraryfolders.vdf (slot '$targetKey' -> '$normalizedLocalLib') with $($appsMap.Count) apps."

# 11. Restart Steam if it was previously running
if ($wasSteamRunning -and $RestartSteam -and (Test-Path -LiteralPath $steamExe)) {
    Write-Log "Restarting Steam..."
    Start-Process -FilePath $steamExe
}

Write-Log "Done! Steam secondary host library is ready."

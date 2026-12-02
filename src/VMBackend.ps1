#Requires -Version 7.0
<#
.SYNOPSIS
    Core backend operations for Hyper-V VM Manager TUI.
    Pure logic layer (no interactive console I/O) with comprehensive edge-case handling.
#>

Set-StrictMode -Version Latest

$script:BackendScriptPath = $PSCommandPath
$script:WorkspaceRoot     = Split-Path -Parent $PSScriptRoot
$script:ConfigFilePath    = Join-Path $script:WorkspaceRoot 'config.json'

function Resolve-WorkspacePath {
    param([string]$PathValue, [string]$BaseDir)
    if ([string]::IsNullOrWhiteSpace($PathValue)) { return $BaseDir }
    if ([System.IO.Path]::IsPathRooted($PathValue)) { return $PathValue }
    return (Join-Path $BaseDir $PathValue)
}

function Initialize-VmManagerConfig {
    $raw = $null
    if (Test-Path -LiteralPath $script:ConfigFilePath) {
        try {
            $raw = Get-Content -LiteralPath $script:ConfigFilePath -Raw -Encoding UTF8 | ConvertFrom-Json -ErrorAction Stop
        } catch {
            Write-Warning "Failed to parse '$($script:ConfigFilePath)': $($_.Exception.Message). Falling back to defaults."
        }
    }

    $getVal = {
        param([string]$Name, $Default)
        if ($null -ne $raw -and ($raw.PSObject.Properties.Name -contains $Name)) {
            $v = $raw.$Name
            if ($null -ne $v -and (-not ($v -is [string] -and [string]::IsNullOrWhiteSpace($v)))) {
                return $v
            }
        }
        return $Default
    }

    $baseName   = [string](& $getVal 'BaseName' 'WinVM')
    $vhdxDirRaw = [string](& $getVal 'VhdxDir' 'VMs')
    $vhdxDir    = Resolve-WorkspacePath -PathValue $vhdxDirRaw -BaseDir $script:WorkspaceRoot

    $originName   = [string](& $getVal 'OriginVhdxName'   "${baseName}Origin.vhdx")
    $templateName = [string](& $getVal 'TemplateVhdxName' "${baseName}Template.vhdx")
    $disksName    = [string](& $getVal 'DisksDirName'     "${baseName}Disks")
    $channelRaw   = [string](& $getVal 'ChannelDir'       'VMChannel')

    $additionalShares = @()
    if ($null -ne $raw -and ($raw.PSObject.Properties.Name -contains 'AdditionalShares') -and $null -ne $raw.AdditionalShares) {
        $additionalShares = @($raw.AdditionalShares)
    }

    $guestCfg = $null
    if ($null -ne $raw -and ($raw.PSObject.Properties.Name -contains 'Guest') -and $null -ne $raw.Guest) {
        $guestCfg = $raw.Guest
    }

    return [ordered]@{
        ConfigFilePath     = $script:ConfigFilePath
        ConfigLoaded       = ($null -ne $raw)
        WorkspaceRoot      = $script:WorkspaceRoot
        Win11Dir           = $vhdxDir
        VhdxDir            = $vhdxDir
        BaseName           = $baseName
        OriginVhdx         = Resolve-WorkspacePath -PathValue $originName   -BaseDir $vhdxDir
        TemplateVhdx       = Resolve-WorkspacePath -PathValue $templateName -BaseDir $vhdxDir
        DisksDir           = Resolve-WorkspacePath -PathValue $disksName    -BaseDir $vhdxDir
        ChannelDir         = Resolve-WorkspacePath -PathValue $channelRaw   -BaseDir $script:WorkspaceRoot
        ChannelShareName   = [string](& $getVal 'ChannelShareName' 'VMChannel')
        AdditionalShares   = $additionalShares
        DefaultSwitch      = [string](& $getVal 'DefaultSwitch'      'Default Switch')
        DefaultCpuCount    = [int](& $getVal    'DefaultCpuCount'    4)
        DefaultCpuMax      = [int](& $getVal    'DefaultCpuMax'      25)
        DefaultCpuReserve  = [int](& $getVal    'DefaultCpuReserve'  10)
        DefaultMemoryMB    = [int](& $getVal    'DefaultMemoryMB'    4096)
        DefaultResolutionX = [int](& $getVal    'DefaultResolutionX' 1920)
        DefaultResolutionY = [int](& $getVal    'DefaultResolutionY' 1080)
        MacPrefix          = [string](& $getVal 'MacPrefix'          '02-15-5D-00')
        LowMmioBytes       = [int64](& $getVal  'LowMmioBytes'       1GB)
        HighMmioBytes      = [int64](& $getVal  'HighMmioBytes'      32GB)
        Guest              = $guestCfg
    }
}

$script:Config   = Initialize-VmManagerConfig
$script:Win11Dir = $script:Config.VhdxDir

#region Helpers & Validation

function Test-IsAdministrator {
    $identity  = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = [Security.Principal.WindowsPrincipal]$identity
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function New-OpResult {
    param(
        [bool]$Success,
        [string]$Message,
        [object]$Data = $null,
        [string[]]$Warnings = @(),
        [string[]]$Logs = @()
    )
    return [pscustomobject]@{
        Success  = $Success
        Message  = $Message
        Data     = $Data
        Warnings = @($Warnings)
        Logs     = @($Logs)
    }
}

function Format-NormalizedPath {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return '' }
    try {
        return [System.IO.Path]::GetFullPath($Path).TrimEnd('\')
    } catch {
        return $Path.Trim().TrimEnd('\')
    }
}

function Format-NormalizedMac {
    param([string]$Mac)
    if ([string]::IsNullOrWhiteSpace($Mac)) { return '' }
    $hex = ($Mac -replace '[^0-9A-Fa-f]', '').ToUpperInvariant()
    if ($hex.Length -ne 12) { return '' }
    return ($hex -replace '(.{2})(?=.)', '$1-')
}

function Test-ValidStaticMac {
    param([string]$Mac)
    $norm = Format-NormalizedMac -Mac $Mac
    if ([string]::IsNullOrEmpty($norm)) { return $false }
    # First octet must be unicast (LSB = 0) and not all-zeros / all-FF
    $hex = $norm -replace '-', ''
    if ($hex -eq '000000000000' -or $hex -eq 'FFFFFFFFFFFF') { return $false }
    $firstByte = [Convert]::ToInt32($hex.Substring(0, 2), 16)
    if (($firstByte -band 1) -ne 0) { return $false }
    return $true
}

function Align-VmMemoryMB {
    param([int]$MemoryMB)
    if ($MemoryMB -lt 512) { $MemoryMB = 512 }
    # Hyper-V requires memory to be an even multiple of 2 MB (round up so we never under-allocate)
    $aligned = [int]([math]::Ceiling($MemoryMB / 2.0) * 2)
    if ($aligned -lt 512) { $aligned = 512 }
    return $aligned
}

function Get-HostHardwareSummary {
    $summary = [ordered]@{
        TotalRamGB       = 0
        FreeRamGB        = 0
        UsedRamGB        = 0
        LogicalCpus      = [Environment]::ProcessorCount
        GpuPartitionable = $false
        GpuName          = 'None detected'
        HyperVAvailable  = $false
        IsAdmin          = Test-IsAdministrator
        Error            = $null
    }

    try {
        $cs = Get-CimInstance -ClassName Win32_ComputerSystem -ErrorAction Stop
        $os = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop
        $summary.TotalRamGB = [math]::Round($cs.TotalPhysicalMemory / 1GB, 1)
        $summary.FreeRamGB  = [math]::Round(($os.FreePhysicalMemory * 1KB) / 1GB, 1)
        $summary.UsedRamGB  = [math]::Max(0.0, [math]::Round($summary.TotalRamGB - $summary.FreeRamGB, 1))
    } catch {
        $summary.Error = $_.Exception.Message
    }

    try {
        Import-Module Hyper-V -ErrorAction Stop
        $summary.HyperVAvailable = $true
        if ($summary.IsAdmin) {
            $gpus = @(Get-VMHostPartitionableGpu -ErrorAction SilentlyContinue)
            if ($gpus.Count -gt 0) {
                $summary.GpuPartitionable = $true
                $summary.GpuName = "$($gpus.Count) partitionable GPU(s)"
            }
        } else {
            $summary.GpuName = 'Requires Admin'
        }
    } catch {
        $summary.HyperVAvailable = $false
        if (-not $summary.Error) { $summary.Error = $_.Exception.Message }
    }

    return [pscustomobject]$summary
}

function Get-UsedMacAddresses {
    $used = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    try {
        $adapters = @(Get-VM -ErrorAction Stop | Get-VMNetworkAdapter -ErrorAction SilentlyContinue)
        foreach ($a in $adapters) {
            $norm = Format-NormalizedMac -Mac $a.MacAddress
            if ($norm) { [void]$used.Add($norm) }
        }
    } catch { }
    return ,$used
}

function Get-NextAvailableMac {
    param(
        [int]$PreferredIndex = 1,
        [System.Collections.Generic.HashSet[string]]$ExtraReserved = $null
    )
    $used = Get-UsedMacAddresses
    if ($ExtraReserved) {
        foreach ($m in $ExtraReserved) { [void]$used.Add($m) }
    }

    # Try preferred index first, then scan 1..65534
    $candidates = @($PreferredIndex) + (1..254)
    foreach ($idx in $candidates) {
        if ($idx -lt 1 -or $idx -gt 65534) { continue }
        $hi = [int][math]::Floor($idx / 256)
        $lo = $idx % 256
        if ($hi -eq 0 -and $lo -eq 0) { continue }
        $mac = "{0}-{1:X2}-{2:X2}" -f $script:Config.MacPrefix, $hi, $lo
        if (-not $used.Contains($mac)) {
            return $mac
        }
    }

    # Fallback: random locally-administered unicast MAC
    $rng = [System.Random]::new()
    for ($try = 0; $try -lt 100; $try++) {
        $b = [byte[]]::new(6)
        $rng.NextBytes($b)
        $b[0] = ($b[0] -bor 0x02) -band 0xFE
        $mac = ($b | ForEach-Object { '{0:X2}' -f $_ }) -join '-'
        if (-not $used.Contains($mac)) { return $mac }
    }
    return "$($script:Config.MacPrefix)-FE-FE"
}

function Get-NextAvailableVmIndex {
    param(
        [string]$BaseName = $script:Config.BaseName,
        [System.Collections.Generic.HashSet[int]]$ExtraReserved = $null
    )

    $usedIndices = [System.Collections.Generic.HashSet[int]]::new()
    if ($ExtraReserved) {
        foreach ($rIdx in $ExtraReserved) { [void]$usedIndices.Add($rIdx) }
    }
    $pattern = '^' + [regex]::Escape($BaseName) + '-(\d+)$'

    # Check existing Hyper-V VMs
    try {
        foreach ($vm in @(Get-VM -ErrorAction SilentlyContinue)) {
            if ($vm.Name -match $pattern) {
                $parsedIdx = 0
                if ([int]::TryParse($matches[1], [ref]$parsedIdx) -and $parsedIdx -gt 0) {
                    [void]$usedIndices.Add($parsedIdx)
                }
            }
        }
    } catch { }

    # Check existing VHDX files in DisksDir
    if (Test-Path -LiteralPath $script:Config.DisksDir) {
        foreach ($f in @(Get-ChildItem -LiteralPath $script:Config.DisksDir -Filter '*.vhdx' -File -ErrorAction SilentlyContinue)) {
            $stem = [System.IO.Path]::GetFileNameWithoutExtension($f.Name)
            if ($stem -match $pattern) {
                $parsedIdx = 0
                if ([int]::TryParse($matches[1], [ref]$parsedIdx) -and $parsedIdx -gt 0) {
                    [void]$usedIndices.Add($parsedIdx)
                }
            }
        }
    }

    $i = 1
    while ($usedIndices.Contains($i)) { $i++ }
    return $i
}

function Get-AvailableVmSwitches {
    try {
        Import-Module Hyper-V -ErrorAction Stop
        $switches = @(Get-VMSwitch -ErrorAction Stop | Select-Object -ExpandProperty Name)
        if ($switches.Count -gt 0) { return $switches }
    } catch { }
    return @($script:Config.DefaultSwitch)
}

function Format-VmUptime {
    param([TimeSpan]$Uptime)
    if ($null -eq $Uptime -or $Uptime.TotalSeconds -lt 1) { return '-' }
    if ($Uptime.Days -gt 0) {
        return ('{0}d {1:D2}:{2:D2}:{3:D2}' -f $Uptime.Days, $Uptime.Hours, $Uptime.Minutes, $Uptime.Seconds)
    }
    return ('{0:D2}:{1:D2}:{2:D2}' -f $Uptime.Hours, $Uptime.Minutes, $Uptime.Seconds)
}

#endregion

#region VHDX & Safety Checks

function Get-VhdxParentChain {
    <#
    .SYNOPSIS
        Returns the full normalized path chain starting at $VhdxPath up through all ParentPaths.
    #>
    param(
        [string]$VhdxPath,
        [switch]$ThrowOnError
    )
    $chain = [System.Collections.Generic.List[string]]::new()
    $visited = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)

    $current = Format-NormalizedPath $VhdxPath
    while (-not [string]::IsNullOrEmpty($current) -and -not $visited.Contains($current)) {
        [void]$visited.Add($current)
        [void]$chain.Add($current)
        if (-not (Test-Path -LiteralPath $current)) { break }
        try {
            $vhd = Get-VHD -Path $current -ErrorAction Stop
            if ([string]::IsNullOrWhiteSpace($vhd.ParentPath)) { break }
            $current = Format-NormalizedPath $vhd.ParentPath
        } catch {
            if ($ThrowOnError) { throw }
            break
        }
    }
    return @($chain)
}

function Get-VhdxDependentVms {
    <#
    .SYNOPSIS
        Finds all Hyper-V VMs whose attached VHDX (or any ancestor in its differencing chain) matches $VhdxPath.
    #>
    param(
        [string]$VhdxPath,
        [switch]$OnlyActive,
        [switch]$ThrowOnError
    )
    $target = Format-NormalizedPath $VhdxPath
    $dependents = [System.Collections.Generic.List[object]]::new()

    try {
        Import-Module Hyper-V -ErrorAction Stop
        $vms = @(Get-VM -ErrorAction Stop)
    } catch {
        if ($ThrowOnError) { throw }
        return @()
    }

    foreach ($vm in $vms) {
        if ($OnlyActive -and $vm.State -eq 'Off') { continue }
        $drives = if ($ThrowOnError) {
            @(Get-VMHardDiskDrive -VM $vm -ErrorAction Stop)
        } else {
            @(Get-VMHardDiskDrive -VM $vm -ErrorAction SilentlyContinue)
        }
        foreach ($d in $drives) {
            if ([string]::IsNullOrWhiteSpace($d.Path)) { continue }
            $chain = Get-VhdxParentChain -VhdxPath $d.Path -ThrowOnError:$ThrowOnError
            if ($chain -contains $target) {
                [void]$dependents.Add([pscustomobject]@{
                    VMId     = $vm.Id
                    VMName   = $vm.Name
                    State    = $vm.State.ToString()
                    DiskPath = $d.Path
                    IsDirect = ((Format-NormalizedPath $d.Path) -ieq $target)
                })
                break
            }
        }
    }
    return @($dependents)
}

function Get-VhdxChildDisksInFolder {
    <#
    .SYNOPSIS
        Scans DisksDir for any VHDX/AVHDX whose parent chain includes $ParentVhdxPath (even if orphaned from Hyper-V).
    #>
    param(
        [string]$ParentVhdxPath,
        [switch]$ThrowOnUnreadable
    )
    $target = Format-NormalizedPath $ParentVhdxPath
    $children = [System.Collections.Generic.List[string]]::new()

    if (-not (Test-Path -LiteralPath $script:Config.DisksDir)) { return @() }
    $diskFiles = @(Get-ChildItem -LiteralPath $script:Config.DisksDir -File -ErrorAction SilentlyContinue | Where-Object { $_.Extension -in @('.vhdx', '.avhdx') })
    foreach ($f in $diskFiles) {
        $norm = Format-NormalizedPath $f.FullName
        if ($norm -ieq $target) { continue }
        if ($ThrowOnUnreadable) {
            try {
                $null = Get-VHD -Path $norm -ErrorAction Stop
            } catch {
                throw "Unable to inspect '$($f.Name)' for parent chain (in use or insufficient permissions): $($_.Exception.Message)"
            }
        }
        $chain = Get-VhdxParentChain -VhdxPath $norm -ThrowOnError:$ThrowOnUnreadable
        if ($chain -contains $target) {
            [void]$children.Add($norm)
        }
    }
    return @($children)
}

function Get-ProtectedVhdxReason {
    <#
    .SYNOPSIS
        Returns a non-empty reason string if $VhdxPath must NOT be deleted when deleting $ExcludeVmId.
        Fails closed (protects the disk) if Hyper-V dependencies cannot be verified.
        Returns $null only when verified safe to delete.
    #>
    param(
        [string]$VhdxPath,
        [guid]$ExcludeVmId = [guid]::Empty
    )
    $norm = Format-NormalizedPath $VhdxPath
    if ([string]::IsNullOrEmpty($norm)) { return 'Empty path' }

    $originNorm   = Format-NormalizedPath $script:Config.OriginVhdx
    $templateNorm = Format-NormalizedPath $script:Config.TemplateVhdx
    $leaf         = Split-Path -Leaf $norm

    if ($norm -ieq $originNorm)   { return 'Protected Origin VHDX' }
    if ($norm -ieq $templateNorm) { return 'Protected Template VHDX' }
    if ($leaf -match '(?i)(Origin|Template|Backup)') { return "Protected base/backup disk ($leaf)" }

    # Check if attached to or parent of another VM (fail closed if Hyper-V cannot be queried)
    try {
        $deps = @(Get-VhdxDependentVms -VhdxPath $norm -ThrowOnError | Where-Object { $_.VMId -ne $ExcludeVmId })
        if ($deps.Count -gt 0) {
            $names = ($deps | Select-Object -ExpandProperty VMName) -join ', '
            return "In use by other VM(s): $names"
        }
    } catch {
        return "Protected (could not verify Hyper-V dependencies: $($_.Exception.Message))"
    }

    # Check if parent of any orphaned differencing disk in DisksDir
    try {
        $children = @(Get-VhdxChildDisksInFolder -ParentVhdxPath $norm -ThrowOnUnreadable)
        if ($children.Count -gt 0) {
            return "Parent of $($children.Count) differencing disk(s)"
        }
    } catch {
        return "Protected ($($_.Exception.Message))"
    }

    return $null
}

#endregion

#region VM Inventory & Inspection

function Parse-KvpExchangeXmlItems {
    param([string[]]$XmlItems)
    $map = @{}
    if (-not $XmlItems) { return $map }
    foreach ($raw in $XmlItems) {
        if ([string]::IsNullOrWhiteSpace($raw)) { continue }
        try {
            $xml = [xml]$raw
            $nameNode = $xml.SelectSingleNode("//PROPERTY[@NAME='Name']/VALUE")
            $dataNode = $xml.SelectSingleNode("//PROPERTY[@NAME='Data']/VALUE")
            if ($nameNode -and $nameNode.InnerText) {
                $map[$nameNode.InnerText] = if ($dataNode) { $dataNode.InnerText } else { '' }
            }
        } catch { }
    }
    return $map
}

function Get-VmKvpInfoMap {
    <#
    .SYNOPSIS
        Queries Hyper-V KVP Data Exchange (root\virtualization\v2 Msvm_KvpExchangeComponent)
        for all VMs in a single fast CIM call. Returns hashtable keyed by VM GUID string (lowercase):
          @{ GuestHostName = '...'; SetupState = '...' }
    #>
    $result = @{}
    try {
        $comps = @(Get-CimInstance -Namespace 'root\virtualization\v2' -ClassName 'Msvm_KvpExchangeComponent' -ErrorAction Stop)
        foreach ($c in $comps) {
            if ([string]::IsNullOrWhiteSpace($c.SystemName)) { continue }
            $key = $c.SystemName.ToLowerInvariant()
            $intrinsic = Parse-KvpExchangeXmlItems -XmlItems $c.GuestIntrinsicExchangeItems
            $guest     = Parse-KvpExchangeXmlItems -XmlItems $c.GuestExchangeItems

            $fqdn = if ($intrinsic.ContainsKey('FullyQualifiedDomainName')) { [string]$intrinsic['FullyQualifiedDomainName'] } else { '' }
            $shortHost = if (-not [string]::IsNullOrWhiteSpace($fqdn)) { ($fqdn -split '\.')[0].Trim() } else { '' }
            $setupState = if ($guest.ContainsKey('SetupState')) { ([string]$guest['SetupState']).Trim().ToLowerInvariant() } else { '' }

            $result[$key] = [pscustomobject]@{
                GuestHostName = $shortHost
                SetupState    = $setupState
            }
        }
    } catch { }
    return $result
}

function Get-ExpectedGuestHostName {
    param(
        [string]$MacAddress,
        [bool]$IsManaged
    )
    if (-not $IsManaged) { return '' }
    $norm = Format-NormalizedMac -Mac $MacAddress
    if ([string]::IsNullOrEmpty($norm) -or $norm -eq '00-00-00-00-00-00') { return '' }
    $lastHex = $norm.Substring($norm.Length - 2, 2)
    return "$($script:Config.BaseName)-$lastHex"
}

$script:KnownOriginGuestHostName = ''

function Test-IsOriginVmObject {
    param([string]$VmName, [object[]]$DiskPaths)
    if ($VmName -match '(?i)(Origin|Template|Master)') { return $true }
    foreach ($p in @($DiskPaths)) {
        if ($p -and (Split-Path -Leaf $p) -match '(?i)(Origin|Template)') { return $true }
    }
    return $false
}

function Resolve-VmSetupStatus {
    <#
    .SYNOPSIS
        Determines whether a Running VM is still in first-boot setup based on:
        1. Explicit KVP SetupState ('setup'/'initializing'/'rebooting' vs 'ready'/'done')
        2. Dynamic Origin guest hostname pulled live from running <BaseName>Origin VM via KVP
        3. Built-in KVP GuestHostName vs expected <BaseName>-<MAC_LAST_HEX>
        4. Whether the VM was newly created or already in setup (bridges early boot/reboot KVP gap)
    #>
    param(
        [string]$VmState,
        [bool]$IsManaged,
        [string]$MacAddress,
        [string]$GuestHostName,
        [string]$KvpSetupState,
        [bool]$IsNewlyCreated = $false,
        [bool]$WasSettingUp = $false,
        [string]$OriginGuestHostName = $script:KnownOriginGuestHostName
    )
    if ($VmState -ne 'Running') { return $false }

    # 1. Explicit guest KVP SetupState takes highest priority
    if ($KvpSetupState -in @('setup','initializing','init','rebooting','configuring','firstboot')) {
        return $true
    }
    if ($KvpSetupState -in @('ready','done','complete','completed')) {
        return $false
    }

    # 2. If a managed clone still reports Origin's desktop hostname, it hasn't completed first-boot rename/reboot yet
    if ($IsManaged -and (-not [string]::IsNullOrEmpty($OriginGuestHostName)) -and (-not [string]::IsNullOrEmpty($GuestHostName))) {
        if ($GuestHostName -ieq $OriginGuestHostName) {
            return $true
        }
    }

    # 3. Managed VM hostname check against <BaseName>-<MAC_LAST_HEX> (also accepts without hyphen)
    $expected = Get-ExpectedGuestHostName -MacAddress $MacAddress -IsManaged $IsManaged
    if (-not [string]::IsNullOrEmpty($expected)) {
        if (-not [string]::IsNullOrEmpty($GuestHostName)) {
            $normGuest = ($GuestHostName -replace '[-_\s]', '')
            $normExp   = ($expected -replace '[-_\s]', '')
            return ($normGuest -ine $normExp)
        }
        # KVP not reporting yet: bridge boot/reboot gap if newly created or already in setup
        if ($IsNewlyCreated -or $WasSettingUp) { return $true }
    } elseif ($IsNewlyCreated -or $WasSettingUp) {
        return [string]::IsNullOrEmpty($GuestHostName)
    }

    return $false
}

function Normalize-VmMatchKey {
    param([string]$Name)
    if ([string]::IsNullOrWhiteSpace($Name)) { return '' }
    $n = $Name.Trim().ToLowerInvariant()
    # Normalize leading zeros after hyphen (e.g. winvm-01 -> winvm-1)
    if ($n -match '^(.+?)-0+([1-9][0-9]*)$') {
        $n = "$($matches[1])-$($matches[2])"
    }
    return $n
}

function Get-ParsecWaitingMap {
    <#
    .SYNOPSIS
        Reads *.waiting trigger files from VMChannel and returns a hashtable mapping
        normalized VM/hostname keys to waiting metadata (@{ File; VmTag; Status; Timestamp }).
    #>
    $map = @{}
    $dir = $script:Config.ChannelDir
    if (-not (Test-Path -LiteralPath $dir)) { return $map }

    foreach ($f in @(Get-ChildItem -LiteralPath $dir -Filter '*.waiting' -File -ErrorAction SilentlyContinue)) {
        $stem   = [System.IO.Path]::GetFileNameWithoutExtension($f.Name)
        $status = 'WAITING_FOR_PARSEC_LOGIN'
        $vmTag  = $stem
        $ts     = ''
        try {
            foreach ($line in @(Get-Content -LiteralPath $f.FullName -ErrorAction SilentlyContinue)) {
                if ($line -match '^\s*STATUS\s*=\s*(.+)$')    { $status = $matches[1].Trim() }
                elseif ($line -match '^\s*VM\s*=\s*(.+)$')    { $vmTag  = $matches[1].Trim() }
                elseif ($line -match '^\s*TIMESTAMP\s*=\s*(.+)$') { $ts = $matches[1].Trim() }
            }
        } catch { }

        $info = [pscustomobject]@{
            File      = $f.Name
            FullPath  = $f.FullName
            VmTag     = $vmTag
            Status    = $status
            Timestamp = $ts
        }

        foreach ($cand in @($stem, $vmTag, (Normalize-VmMatchKey $stem), (Normalize-VmMatchKey $vmTag))) {
            if (-not [string]::IsNullOrWhiteSpace($cand)) {
                $map[$cand.ToLowerInvariant()] = $info
            }
        }
    }
    return $map
}

function Find-VmParsecWaitingInfo {
    param(
        [hashtable]$WaitingMap,
        [string]$VmName,
        [string]$GuestHostName,
        [string]$MacAddress,
        [bool]$IsManaged,
        [string]$VmState
    )
    if ($VmState -ne 'Running' -or -not $WaitingMap -or $WaitingMap.Count -eq 0) { return $null }

    $expected = Get-ExpectedGuestHostName -MacAddress $MacAddress -IsManaged $IsManaged
    # For managed clones with a known expected hex guest hostname (e.g. WinVM-0A for WinVM-10),
    # do NOT fall back to $VmName — decimal VM names (WinVM-10) can collide with another VM's hex hostname (WinVM-16 -> WinVM-10).
    $keys = if ($IsManaged -and (-not [string]::IsNullOrEmpty($expected))) {
        @(
            $GuestHostName,
            $expected,
            (Normalize-VmMatchKey $GuestHostName),
            (Normalize-VmMatchKey $expected)
        )
    } else {
        @(
            $GuestHostName,
            $VmName,
            (Normalize-VmMatchKey $GuestHostName),
            (Normalize-VmMatchKey $VmName)
        )
    }
    foreach ($k in $keys) {
        if ([string]::IsNullOrWhiteSpace($k)) { continue }
        $kl = $k.ToLowerInvariant()
        if ($WaitingMap.ContainsKey($kl)) { return $WaitingMap[$kl] }
    }
    return $null
}

function Get-ManagedVmInventory {
    param(
        [System.Collections.Generic.HashSet[guid]]$NewlyCreatedIds = $null
    )
    try {
        Import-Module Hyper-V -ErrorAction Stop
        $vms = @(Get-VM -ErrorAction Stop)
    } catch {
        return New-OpResult -Success $false -Message "Unable to query Hyper-V: $($_.Exception.Message)" -Data @()
    }

    $kvpMap     = Get-VmKvpInfoMap
    $waitingMap = Get-ParsecWaitingMap

    # Pull Origin VM's desktop hostname dynamically whenever an Origin VM is running & reporting via KVP
    foreach ($v0 in $vms) {
        $vk = $v0.Id.ToString().ToLowerInvariant()
        if ($kvpMap.ContainsKey($vk) -and (-not [string]::IsNullOrWhiteSpace($kvpMap[$vk].GuestHostName))) {
            $dPaths = @(Get-VMHardDiskDrive -VM $v0 -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Path)
            if (Test-IsOriginVmObject -VmName $v0.Name -DiskPaths $dPaths) {
                $script:KnownOriginGuestHostName = $kvpMap[$vk].GuestHostName
            }
        }
    }

    # Detect duplicate VM names
    $nameCounts = @{}
    foreach ($vm in $vms) {
        $k = $vm.Name.ToLowerInvariant()
        if ($nameCounts.ContainsKey($k)) { $nameCounts[$k]++ } else { $nameCounts[$k] = 1 }
    }

    $items = [System.Collections.Generic.List[object]]::new()
    foreach ($vm in $vms) {
        $proc = $null
        $mem  = $null
        $nics = @()
        $disks = @()
        $gpuAdapters = @()

        try { $proc = Get-VMProcessor -VM $vm -ErrorAction SilentlyContinue } catch { }
        try { $mem  = Get-VMMemory -VM $vm -ErrorAction SilentlyContinue } catch { }
        try { $nics = @(Get-VMNetworkAdapter -VM $vm -ErrorAction SilentlyContinue) } catch { }
        try { $disks = @(Get-VMHardDiskDrive -VM $vm -ErrorAction SilentlyContinue) } catch { }
        try { $gpuAdapters = @(Get-VMGpuPartitionAdapter -VM $vm -ErrorAction SilentlyContinue) } catch { }

        $primaryNic = $nics | Select-Object -First 1
        $mac = if ($primaryNic) { Format-NormalizedMac $primaryNic.MacAddress } else { '-' }
        $switchName = if ($primaryNic -and $primaryNic.SwitchName) { $primaryNic.SwitchName } else { '-' }
        $ip = '-'
        if ($primaryNic -and $primaryNic.IPAddresses) {
            $ipv4 = $primaryNic.IPAddresses | Where-Object { $_ -match '^\d+\.\d+\.\d+\.\d+$' } | Select-Object -First 1
            if ($ipv4) { $ip = $ipv4 }
        }

        # Disk health check
        $diskHealth = 'OK'
        $diskDetails = [System.Collections.Generic.List[object]]::new()
        if ($disks.Count -eq 0) {
            $diskHealth = 'No Disk'
        } else {
            foreach ($d in $disks) {
                $p = $d.Path
                $exists = (-not [string]::IsNullOrWhiteSpace($p)) -and (Test-Path -LiteralPath $p)
                $parentPath = ''
                $parentExists = $true
                $vhdType = ''
                $fileSizeBytes = [int64]-1
                $parentSizeBytes = [int64]-1
                if ($exists) {
                    try {
                        $fi = Get-Item -LiteralPath $p -ErrorAction Stop
                        $fileSizeBytes = [int64]$fi.Length
                    } catch { }
                    try {
                        $vhdInfo = Get-VHD -Path $p -ErrorAction Stop
                        $vhdType = $vhdInfo.VhdType.ToString()
                        if ($fileSizeBytes -lt 0 -and $vhdInfo.PSObject.Properties['FileSize']) {
                            $fileSizeBytes = [int64]$vhdInfo.FileSize
                        }
                        if (-not [string]::IsNullOrWhiteSpace($vhdInfo.ParentPath)) {
                            $parentPath = $vhdInfo.ParentPath
                            $parentExists = Test-Path -LiteralPath $parentPath
                            if (-not $parentExists) {
                                $diskHealth = 'Broken Parent'
                            } else {
                                try {
                                    $pfi = Get-Item -LiteralPath $parentPath -ErrorAction Stop
                                    $parentSizeBytes = [int64]$pfi.Length
                                } catch { }
                            }
                        }
                    } catch {
                        $vhdType = 'Unreadable'
                    }
                } else {
                    $diskHealth = 'Missing VHDX'
                }
                [void]$diskDetails.Add([pscustomobject]@{
                    Path            = $p
                    Exists          = $exists
                    FileSizeBytes   = $fileSizeBytes
                    VhdType         = $vhdType
                    ParentPath      = $parentPath
                    ParentExists    = $parentExists
                    ParentSizeBytes = $parentSizeBytes
                })
            }
        }

        $diskPaths = @($diskDetails | ForEach-Object { $_.Path })
        $isManaged = ($vm.Name -like "$($script:Config.BaseName)-*") -and (-not (Test-IsOriginVmObject -VmName $vm.Name -DiskPaths $diskPaths))
        $sortOrder = 999999
        if ($vm.Name -match ('^' + [regex]::Escape($script:Config.BaseName) + '-(\d+)$')) {
            $parsedSort = 0
            if ([int]::TryParse($matches[1], [ref]$parsedSort)) {
                $sortOrder = $parsedSort
            }
        }

        $vmKey      = $vm.Id.ToString().ToLowerInvariant()
        $kvpEntry   = if ($kvpMap.ContainsKey($vmKey)) { $kvpMap[$vmKey] } else { $null }
        $guestHost  = if ($kvpEntry) { $kvpEntry.GuestHostName } else { '' }
        $kvpSetup   = if ($kvpEntry) { $kvpEntry.SetupState } else { '' }
        $isNewVm    = ($null -ne $NewlyCreatedIds) -and $NewlyCreatedIds.Contains($vm.Id)
        $isSettingUp = Resolve-VmSetupStatus -VmState $vm.State.ToString() -IsManaged $isManaged -MacAddress $mac -GuestHostName $guestHost -KvpSetupState $kvpSetup -IsNewlyCreated $isNewVm
        $parsecWait  = Find-VmParsecWaitingInfo -WaitingMap $waitingMap -VmName $vm.Name -GuestHostName $guestHost -MacAddress $mac -IsManaged $isManaged -VmState $vm.State.ToString()

        [void]$items.Add([pscustomobject]@{
            Id                   = $vm.Id
            Name                 = $vm.Name
            DuplicateName        = ($nameCounts[$vm.Name.ToLowerInvariant()] -gt 1)
            IsManaged            = $isManaged
            SortOrder            = $sortOrder
            State                = $vm.State.ToString()
            Status               = $vm.Status
            Generation           = $vm.Generation
            CpuCount             = if ($proc) { [int]$proc.Count } else { [int]$vm.ProcessorCount }
            CpuMax               = if ($proc) { [int]$proc.Maximum } else { 100 }
            CpuReserve           = if ($proc) { [int]$proc.Reserve } else { 0 }
            CpuUsage             = [int]$vm.CPUUsage
            MemoryAssignedMB     = [int][math]::Round($vm.MemoryAssigned / 1MB)
            MemoryStartupMB      = if ($mem) { [int][math]::Round($mem.Startup / 1MB) } else { [int][math]::Round($vm.MemoryStartup / 1MB) }
            DynamicMemoryEnabled = if ($mem) { [bool]$mem.DynamicMemoryEnabled } else { [bool]$vm.DynamicMemoryEnabled }
            Uptime               = Format-VmUptime $vm.Uptime
            HasGpuP              = ($gpuAdapters.Count -gt 0)
            MacAddress           = $mac
            IpAddress            = $ip
            SwitchName           = $switchName
            DiskHealth           = $diskHealth
            Disks                = @($diskDetails)
            CheckpointType       = $vm.CheckpointType.ToString()
            Path                 = $vm.Path
            GuestHostName        = $guestHost
            KvpSetupState        = $kvpSetup
            IsSettingUp          = $isSettingUp
            WaitingForParsec     = ($null -ne $parsecWait)
            ParsecWaitingInfo    = $parsecWait
        })
    }

    $sorted = @($items | Sort-Object -Property @{Expression = { -not $_.IsManaged }}, SortOrder, Name)
    return New-OpResult -Success $true -Message "Loaded $($sorted.Count) VM(s)." -Data $sorted
}

function Update-VmLiveStats {
    <#
    .SYNOPSIS
        Fast lightweight live poll (single Get-VM + KVP CIM call, no slow VHDX inspection).
        Updates State, CPUUsage, MemoryAssignedMB, Uptime, IP, GuestHostName, IsSettingUp, and host FreeRamGB in place.
        Returns @{ Changed = [bool]; NeedsFullRefresh = [bool]; SetupCompleted = [object[]] }.
    #>
    param(
        [object[]]$CurrentVms,
        [object]$HostSummary,
        [System.Collections.Generic.HashSet[guid]]$NewlyCreatedIds = $null
    )
    $changed        = $false
    $needsFull      = $false
    $setupCompleted = [System.Collections.Generic.List[object]]::new()
    $parsecEntered  = [System.Collections.Generic.List[string]]::new()
    $parsecCleared  = [System.Collections.Generic.List[string]]::new()

    try {
        $liveVms = @(Get-VM -ErrorAction Stop)
    } catch {
        return [pscustomobject]@{ Changed = $false; NeedsFullRefresh = $false; SetupCompleted = @(); ParsecEntered = @(); ParsecCleared = @() }
    }

    if ($liveVms.Count -ne $CurrentVms.Count) {
        return [pscustomobject]@{ Changed = $true; NeedsFullRefresh = $true; SetupCompleted = @(); ParsecEntered = @(); ParsecCleared = @() }
    }

    $kvpMap     = Get-VmKvpInfoMap
    $waitingMap = Get-ParsecWaitingMap

    $byId = @{}
    foreach ($v in $CurrentVms) { $byId[$v.Id] = $v }

    # Refresh known Origin VM desktop hostname dynamically whenever Origin is running
    foreach ($lv0 in $liveVms) {
        $vk = $lv0.Id.ToString().ToLowerInvariant()
        if ($kvpMap.ContainsKey($vk) -and (-not [string]::IsNullOrWhiteSpace($kvpMap[$vk].GuestHostName)) -and $byId.ContainsKey($lv0.Id)) {
            $c0 = $byId[$lv0.Id]
            $dPaths = @($c0.Disks | ForEach-Object { $_.Path })
            if (Test-IsOriginVmObject -VmName $c0.Name -DiskPaths $dPaths) {
                $script:KnownOriginGuestHostName = $kvpMap[$vk].GuestHostName
            }
        }
    }

    foreach ($lv in $liveVms) {
        if (-not $byId.ContainsKey($lv.Id)) {
            return [pscustomobject]@{ Changed = $true; NeedsFullRefresh = $true; SetupCompleted = @(); ParsecEntered = @(); ParsecCleared = @() }
        }
        $cur      = $byId[$lv.Id]
        $newState = $lv.State.ToString()
        $newCpu   = [int]$lv.CPUUsage
        $newRam   = [int][math]::Round($lv.MemoryAssigned / 1MB)
        $newUp    = Format-VmUptime $lv.Uptime

        # Pick up IPv4 and dynamic MAC once a newly started VM boots integration services
        if ($newState -eq 'Running' -and ($cur.IpAddress -eq '-' -or $cur.MacAddress -in @('-', '', '00-00-00-00-00-00'))) {
            try {
                $nic = Get-VMNetworkAdapter -VM $lv -ErrorAction SilentlyContinue | Select-Object -First 1
                if ($nic) {
                    if ($cur.MacAddress -in @('-', '', '00-00-00-00-00-00') -and (-not [string]::IsNullOrWhiteSpace($nic.MacAddress))) {
                        $normMac = Format-NormalizedMac $nic.MacAddress
                        if ($normMac -and $normMac -ne '00-00-00-00-00-00' -and $cur.MacAddress -ne $normMac) {
                            $cur.MacAddress = $normMac
                            $changed = $true
                        }
                    }
                    if ($cur.IpAddress -eq '-' -and $nic.IPAddresses) {
                        $ipv4 = $nic.IPAddresses | Where-Object { $_ -match '^\d+\.\d+\.\d+\.\d+$' } | Select-Object -First 1
                        if ($ipv4) {
                            $cur.IpAddress = $ipv4
                            $changed = $true
                        }
                    }
                }
            } catch { }
        } elseif ($newState -eq 'Off' -and $cur.IpAddress -ne '-') {
            $cur.IpAddress = '-'
            $changed = $true
        }

        $vmKey     = $lv.Id.ToString().ToLowerInvariant()
        $kvpEntry  = if ($kvpMap.ContainsKey($vmKey)) { $kvpMap[$vmKey] } else { $null }
        $newHost   = if ($kvpEntry) { $kvpEntry.GuestHostName } else { '' }
        $newKvpSt  = if ($kvpEntry) { $kvpEntry.SetupState } else { '' }
        $isNewVm   = ($null -ne $NewlyCreatedIds) -and $NewlyCreatedIds.Contains($lv.Id)
        $wasSetup  = [bool]$cur.IsSettingUp
        $nowSetup  = Resolve-VmSetupStatus -VmState $newState -IsManaged ([bool]$cur.IsManaged) -MacAddress $cur.MacAddress -GuestHostName $newHost -KvpSetupState $newKvpSt -IsNewlyCreated $isNewVm -WasSettingUp $wasSetup

        $wasParsecWait = [bool]$cur.WaitingForParsec
        $newParsecInfo = Find-VmParsecWaitingInfo -WaitingMap $waitingMap -VmName $cur.Name -GuestHostName $newHost -MacAddress $cur.MacAddress -IsManaged ([bool]$cur.IsManaged) -VmState $newState
        $nowParsecWait = ($null -ne $newParsecInfo)

        if (-not $wasParsecWait -and $nowParsecWait) {
            [void]$parsecEntered.Add($cur.Name)
        } elseif ($wasParsecWait -and -not $nowParsecWait -and $newState -eq 'Running') {
            [void]$parsecCleared.Add($cur.Name)
        }

        # Detect completion of first-boot setup
        if ($wasSetup -and (-not $nowSetup) -and $newState -eq 'Running') {
            if ($null -ne $NewlyCreatedIds) { [void]$NewlyCreatedIds.Remove($lv.Id) }
            [void]$setupCompleted.Add([pscustomobject]@{ Name = $cur.Name; GuestHostName = $newHost })
        } elseif ($isNewVm -and (-not $nowSetup) -and $newState -eq 'Running') {
            [void]$NewlyCreatedIds.Remove($lv.Id)
        }

        $parsecMetaChanged = ($cur.WaitingForParsec -ne $nowParsecWait) -or (
            $nowParsecWait -and (
                $null -eq $cur.ParsecWaitingInfo -or
                $cur.ParsecWaitingInfo.Timestamp -ne $newParsecInfo.Timestamp -or
                $cur.ParsecWaitingInfo.File -ne $newParsecInfo.File
            )
        )

        if ($cur.State -ne $newState -or $cur.CpuUsage -ne $newCpu -or $cur.MemoryAssignedMB -ne $newRam -or $cur.Uptime -ne $newUp -or $cur.GuestHostName -ne $newHost -or $cur.KvpSetupState -ne $newKvpSt -or $cur.IsSettingUp -ne $nowSetup -or $parsecMetaChanged) {
            $cur.State             = $newState
            $cur.Status            = $lv.Status
            $cur.CpuUsage          = $newCpu
            $cur.MemoryAssignedMB  = $newRam
            $cur.Uptime            = $newUp
            $cur.GuestHostName     = $newHost
            $cur.KvpSetupState     = $newKvpSt
            $cur.IsSettingUp       = $nowSetup
            $cur.WaitingForParsec  = $nowParsecWait
            $cur.ParsecWaitingInfo = $newParsecInfo
            $changed = $true
        }
    }

    if ($HostSummary) {
        try {
            $os = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop
            $newFree = [math]::Round(($os.FreePhysicalMemory * 1KB) / 1GB, 1)
            $newUsed = [math]::Max(0.0, [math]::Round($HostSummary.TotalRamGB - $newFree, 1))
            if ($HostSummary.FreeRamGB -ne $newFree -or ($HostSummary.PSObject.Properties['UsedRamGB'] -and $HostSummary.UsedRamGB -ne $newUsed)) {
                $HostSummary.FreeRamGB = $newFree
                if ($HostSummary.PSObject.Properties['UsedRamGB']) {
                    $HostSummary.UsedRamGB = $newUsed
                }
                $changed = $true
            }
        } catch { }
    }

    return [pscustomobject]@{
        Changed        = $changed
        NeedsFullRefresh = $needsFull
        SetupCompleted = @($setupCompleted)
        ParsecEntered  = @($parsecEntered)
        ParsecCleared  = @($parsecCleared)
    }
}

#endregion

#region Power Operations

function Invoke-VmPowerAction {
    param(
        [Parameter(Mandatory)][guid]$VMId,
        [Parameter(Mandatory)][ValidateSet('Start','ShutDown','TurnOff','Restart','Save','Pause','Resume','Connect')][string]$Action
    )
    try {
        Import-Module Hyper-V -ErrorAction Stop
        $vm = Get-VM -Id $VMId -ErrorAction Stop
    } catch {
        return New-OpResult -Success $false -Message "VM not found ($VMId): $($_.Exception.Message)"
    }

    $name  = $vm.Name
    $state = $vm.State.ToString()

    try {
        switch ($Action) {
            'Start' {
                if ($state -eq 'Running') {
                    return New-OpResult -Success $true -Message "'$name' is already Running."
                }
                if ($state -eq 'Paused') {
                    Resume-VM -VM $vm -ErrorAction Stop
                    return New-OpResult -Success $true -Message "Resumed '$name'."
                }
                # Verify disks exist before starting
                foreach ($d in @(Get-VMHardDiskDrive -VM $vm -ErrorAction SilentlyContinue)) {
                    if ($d.Path -and -not (Test-Path -LiteralPath $d.Path)) {
                        return New-OpResult -Success $false -Message "Cannot start '$name': missing VHDX '$($d.Path)'."
                    }
                    if ($d.Path) {
                        $vhd = Get-VHD -Path $d.Path -ErrorAction SilentlyContinue
                        if ($vhd -and $vhd.ParentPath -and -not (Test-Path -LiteralPath $vhd.ParentPath)) {
                            return New-OpResult -Success $false -Message "Cannot start '$name': missing parent VHDX '$($vhd.ParentPath)'."
                        }
                    }
                }
                Start-VM -VM $vm -ErrorAction Stop
                return New-OpResult -Success $true -Message "Started '$name'."
            }
            'ShutDown' {
                if ($state -eq 'Off') {
                    return New-OpResult -Success $true -Message "'$name' is already Off."
                }
                if ($state -eq 'Saved') {
                    return New-OpResult -Success $false -Message "'$name' is in Saved state. Use Force Stop to discard saved state, or Start first."
                }
                if ($state -eq 'Paused') {
                    Resume-VM -VM $vm -ErrorAction Stop
                }
                Stop-VM -VM $vm -Force -ErrorAction Stop
                return New-OpResult -Success $true -Message "Shut down '$name' gracefully."
            }
            'TurnOff' {
                if ($state -eq 'Off') {
                    return New-OpResult -Success $true -Message "'$name' is already Off."
                }
                if ($state -eq 'Saved') {
                    Remove-VMSavedState -VM $vm -ErrorAction Stop
                    return New-OpResult -Success $true -Message "Cleared saved state for '$name' (now Off)."
                }
                Stop-VM -VM $vm -TurnOff -Force -ErrorAction Stop
                return New-OpResult -Success $true -Message "Force stopped '$name'."
            }
            'Restart' {
                if ($state -ne 'Running') {
                    return New-OpResult -Success $false -Message "Cannot restart '$name' because it is $state."
                }
                Restart-VM -VM $vm -Force -ErrorAction Stop
                return New-OpResult -Success $true -Message "Restarted '$name'."
            }
            'Save' {
                if ($state -ne 'Running' -and $state -ne 'Paused') {
                    return New-OpResult -Success $false -Message "Cannot save '$name' in state '$state'."
                }
                Save-VM -VM $vm -ErrorAction Stop
                return New-OpResult -Success $true -Message "Saved '$name'."
            }
            'Pause' {
                if ($state -ne 'Running') {
                    return New-OpResult -Success $false -Message "Cannot pause '$name' because it is $state."
                }
                Suspend-VM -VM $vm -ErrorAction Stop
                return New-OpResult -Success $true -Message "Paused '$name'."
            }
            'Resume' {
                if ($state -ne 'Paused') {
                    return New-OpResult -Success $false -Message "Cannot resume '$name' because it is $state."
                }
                Resume-VM -VM $vm -ErrorAction Stop
                return New-OpResult -Success $true -Message "Resumed '$name'."
            }
            'Connect' {
                $vmconnect = Join-Path $env:SystemRoot 'System32\vmconnect.exe'
                if (-not (Test-Path -LiteralPath $vmconnect)) {
                    return New-OpResult -Success $false -Message 'vmconnect.exe not found on this system.'
                }
                Start-Process -FilePath $vmconnect -ArgumentList @('localhost', '-G', $vm.Id.ToString())
                return New-OpResult -Success $true -Message "Opened VMConnect for '$name'."
            }
        }
    } catch {
        return New-OpResult -Success $false -Message "$Action failed for '$name': $($_.Exception.Message)"
    }
}

#endregion

#region Create, Delete, Relink & GPU-P

function Ensure-TemplateVhdxReady {
    param([switch]$AllowAutoCreateFromOrigin)

    $tplExists    = Test-Path -LiteralPath $script:Config.TemplateVhdx
    $originExists = Test-Path -LiteralPath $script:Config.OriginVhdx

    if (-not $tplExists) {
        if (-not $AllowAutoCreateFromOrigin) {
            return New-OpResult -Success $false -Message "Template VHDX not found: $($script:Config.TemplateVhdx)"
        }
        if (-not $originExists) {
            return New-OpResult -Success $false -Message "Neither Template nor Origin VHDX exists in $($script:Config.Win11Dir)."
        }
        return (Invoke-RefreshTemplateVhdx)
    }

    # Template exists: if Origin was modified since Template was copied AND no VMs/disks depend on Template,
    # automatically refresh Template from Origin so new VMs inherit the latest Origin changes.
    if ($AllowAutoCreateFromOrigin -and $originExists) {
        try {
            $origItem = Get-Item -LiteralPath $script:Config.OriginVhdx -ErrorAction Stop
            $tplItem  = Get-Item -LiteralPath $script:Config.TemplateVhdx -ErrorAction Stop
            $originChanged = ($origItem.LastWriteTimeUtc -ne $tplItem.LastWriteTimeUtc) -or ($origItem.Length -ne $tplItem.Length)

            if ($originChanged) {
                $depVms     = @(Get-VhdxDependentVms -VhdxPath $script:Config.TemplateVhdx -ThrowOnError)
                $childDisks = @(Get-VhdxChildDisksInFolder -ParentVhdxPath $script:Config.TemplateVhdx -ThrowOnUnreadable)

                if ($depVms.Count -eq 0 -and $childDisks.Count -eq 0) {
                    $refRes = Invoke-RefreshTemplateVhdx
                    if (-not $refRes.Success) { return $refRes }
                    $tplLeaf  = Split-Path -Leaf $script:Config.TemplateVhdx
                    $origLeaf = Split-Path -Leaf $script:Config.OriginVhdx
                    return New-OpResult -Success $true -Message "Auto-refreshed $tplLeaf from updated $origLeaf."
                }
            }
        } catch {
            # If dependency verification fails, keep existing Template untouched (fail closed)
        }
    }

    return New-OpResult -Success $true -Message 'Template VHDX is ready.'
}

function Get-TemplateRebuildPlan {
    <#
    .SYNOPSIS
        Pre-flight inspection for Refresh Template & Rebuild VMs from Origin.
        Fails closed if non-admin, Origin VHDX missing/active, or unattached orphaned child disks depend on Template.
        Snapshots exact config of every VM depending on TemplateVhdx so they can be recreated identically.
    #>
    if (-not (Test-IsAdministrator)) {
        return New-OpResult -Success $false -Message 'Refreshing Template VHDX requires Administrator privileges.'
    }
    if (-not (Test-Path -LiteralPath $script:Config.OriginVhdx)) {
        return New-OpResult -Success $false -Message "Origin VHDX not found: $($script:Config.OriginVhdx)"
    }

    try {
        Import-Module Hyper-V -ErrorAction Stop
        $activeOrigin = @(Get-VhdxDependentVms -VhdxPath $script:Config.OriginVhdx -OnlyActive -ThrowOnError)
        if ($activeOrigin.Count -gt 0) {
            $names = ($activeOrigin | ForEach-Object { "$($_.VMName) [$($_.State)]" }) -join ', '
            return New-OpResult -Success $false -Message "Refused: Origin VHDX is in use by active VM(s) ($names). Shut down Origin first."
        }
    } catch {
        return New-OpResult -Success $false -Message "Refused (could not verify Origin VM state): $($_.Exception.Message)"
    }

    $depVms = @()
    $orphanChildren = @()
    if (Test-Path -LiteralPath $script:Config.TemplateVhdx) {
        try {
            $depVms = @(Get-VhdxDependentVms -VhdxPath $script:Config.TemplateVhdx -ThrowOnError)
            $attachedDisks = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
            foreach ($dv in $depVms) {
                if ($dv.DiskPath) { [void]$attachedDisks.Add((Format-NormalizedPath $dv.DiskPath)) }
            }
            $allChildren = @(Get-VhdxChildDisksInFolder -ParentVhdxPath $script:Config.TemplateVhdx -ThrowOnUnreadable)
            $orphanChildren = @($allChildren | Where-Object { -not $attachedDisks.Contains((Format-NormalizedPath $_)) })
        } catch {
            return New-OpResult -Success $false -Message "Refused (could not verify Template dependencies): $($_.Exception.Message)"
        }
    }

    if ($orphanChildren.Count -gt 0) {
        $names = ($orphanChildren | ForEach-Object { Split-Path -Leaf $_ }) -join ', '
        return New-OpResult -Success $false -Message "Refused: $($orphanChildren.Count) orphaned differencing disk(s) depend on Template ($names). Relink or delete them first."
    }

    $specs = [System.Collections.Generic.List[object]]::new()
    foreach ($dv in $depVms) {
        try {
            $vm   = Get-VM -Id $dv.VMId -ErrorAction Stop
            $proc = Get-VMProcessor -VM $vm -ErrorAction SilentlyContinue
            $mem  = Get-VMMemory -VM $vm -ErrorAction SilentlyContinue
            $nic  = Get-VMNetworkAdapter -VM $vm -ErrorAction SilentlyContinue | Select-Object -First 1
            $gpus = @(Get-VMGpuPartitionAdapter -VM $vm -ErrorAction SilentlyContinue)

            $mac = ''
            if ($nic -and -not [string]::IsNullOrWhiteSpace($nic.MacAddress)) {
                $normMac = Format-NormalizedMac $nic.MacAddress
                if ($normMac -and $normMac -ne '00-00-00-00-00-00' -and (Test-ValidStaticMac $normMac)) {
                    $mac = $normMac
                }
            }
            $switchName = if ($nic -and $nic.SwitchName) { [string]$nic.SwitchName } else { $script:Config.DefaultSwitch }

            $startMB = if ($mem) { [int][math]::Round($mem.Startup / 1MB) } else { [int][math]::Round($vm.MemoryStartup / 1MB) }
            $minMB   = if ($mem -and $mem.Minimum -gt 0) { [int][math]::Round($mem.Minimum / 1MB) } else { 512 }
            $maxMB   = if ($mem -and $mem.Maximum -gt 0) { [int][math]::Round($mem.Maximum / 1MB) } else { 1048576 }
            $dynMem  = if ($mem) { [bool]$mem.DynamicMemoryEnabled } else { [bool]$vm.DynamicMemoryEnabled }

            [void]$specs.Add([pscustomobject]@{
                VMId            = $vm.Id
                Name            = $vm.Name
                State           = $vm.State.ToString()
                WasRunning      = ($vm.State -eq 'Running')
                CpuCount        = if ($proc) { [int]$proc.Count }   else { [int]$vm.ProcessorCount }
                CpuMax          = if ($proc) { [int]$proc.Maximum } else { $script:Config.DefaultCpuMax }
                CpuReserve      = if ($proc) { [int]$proc.Reserve } else { $script:Config.DefaultCpuReserve }
                MemoryStartupMB = $startMB
                DynamicMemory   = $dynMem
                MemoryMinMB     = $minMB
                MemoryMaxMB     = $maxMB
                SwitchName      = $switchName
                MacAddress      = $mac
                EnableGpuP      = ($gpus.Count -gt 0)
            })
        } catch {
            return New-OpResult -Success $false -Message "Failed to snapshot VM '$($dv.VMName)': $($_.Exception.Message)"
        }
    }

    return New-OpResult -Success $true -Message "Found $($specs.Count) dependent VM(s) to rebuild." -Data ([pscustomobject]@{
        DependentVms = @($specs)
    })
}

function Invoke-RefreshTemplateVhdx {
    if (-not (Test-IsAdministrator)) {
        return New-OpResult -Success $false -Message 'Refreshing Template VHDX requires Administrator privileges.'
    }
    if (-not (Test-Path -LiteralPath $script:Config.OriginVhdx)) {
        return New-OpResult -Success $false -Message "Origin VHDX not found: $($script:Config.OriginVhdx)"
    }

    # Safety check 1: refuse if Origin VM is currently active/running (copying a live VHDX causes corruption)
    try {
        $activeOrigin = @(Get-VhdxDependentVms -VhdxPath $script:Config.OriginVhdx -OnlyActive -ThrowOnError)
        if ($activeOrigin.Count -gt 0) {
            $names = ($activeOrigin | ForEach-Object { "$($_.VMName) [$($_.State)]" }) -join ', '
            return New-OpResult -Success $false -Message "Refused: Origin VHDX is currently in use by active VM(s) ($names). Shut down Origin first."
        }
    } catch {
        return New-OpResult -Success $false -Message "Refused (could not verify Origin VM state): $($_.Exception.Message)"
    }

    # Safety check 2: refuse if ANY VM or differencing disk depends on TemplateVhdx (fail closed on query errors)
    try {
        $depVms = @(Get-VhdxDependentVms -VhdxPath $script:Config.TemplateVhdx -ThrowOnError)
        $tplLeaf = Split-Path -Leaf $script:Config.TemplateVhdx
        if ($depVms.Count -gt 0) {
            $names = ($depVms | ForEach-Object { "$($_.VMName) [$($_.State)]" }) -join ', '
            return New-OpResult -Success $false -Message "Refused: $($depVms.Count) VM(s) depend on $tplLeaf ($names). Replacing the template would corrupt their differencing disks. Delete those VMs first."
        }

        $childDisks = @(Get-VhdxChildDisksInFolder -ParentVhdxPath $script:Config.TemplateVhdx -ThrowOnUnreadable)
        if ($childDisks.Count -gt 0) {
            $names = ($childDisks | ForEach-Object { Split-Path -Leaf $_ }) -join ', '
            return New-OpResult -Success $false -Message "Refused: $($childDisks.Count) orphaned differencing disk(s) still depend on $tplLeaf ($names). Delete or move them first."
        }
    } catch {
        return New-OpResult -Success $false -Message "Refused (could not verify dependencies): $($_.Exception.Message)"
    }

    # Check free disk space before copying large VHDX
    try {
        $originSize = (Get-Item -LiteralPath $script:Config.OriginVhdx -ErrorAction Stop).Length
        $driveRoot  = [System.IO.Path]::GetPathRoot($script:Config.TemplateVhdx)
        $driveInfo  = [System.IO.DriveInfo]::new($driveRoot)
        if ($driveInfo.AvailableFreeSpace -lt ($originSize + 1GB)) {
            $needGB = [math]::Round(($originSize + 1GB) / 1GB, 1)
            $freeGB = [math]::Round($driveInfo.AvailableFreeSpace / 1GB, 1)
            return New-OpResult -Success $false -Message "Insufficient disk space on $driveRoot (need ${needGB} GB free, only ${freeGB} GB available)."
        }
    } catch { }

    $tmpPath = "$($script:Config.TemplateVhdx).copying"
    try {
        if (Test-Path -LiteralPath $tmpPath) { Remove-Item -LiteralPath $tmpPath -Force -ErrorAction SilentlyContinue }
        Copy-Item -LiteralPath $script:Config.OriginVhdx -Destination $tmpPath -Force -ErrorAction Stop
        if (Test-Path -LiteralPath $script:Config.TemplateVhdx) {
            Remove-Item -LiteralPath $script:Config.TemplateVhdx -Force -ErrorAction Stop
        }
        Move-Item -LiteralPath $tmpPath -Destination $script:Config.TemplateVhdx -Force -ErrorAction Stop
        $tplLeaf  = Split-Path -Leaf $script:Config.TemplateVhdx
        $origLeaf = Split-Path -Leaf $script:Config.OriginVhdx
        return New-OpResult -Success $true -Message "Refreshed $tplLeaf from $origLeaf."
    } catch {
        if (Test-Path -LiteralPath $tmpPath) {
            try { Remove-Item -LiteralPath $tmpPath -Force -ErrorAction SilentlyContinue } catch { }
        }
        return New-OpResult -Success $false -Message "Failed to refresh Template VHDX: $($_.Exception.Message)"
    }
}

function New-ManagedVm {
    param(
        [Parameter(Mandatory)][string]$Name,
        [int]$CpuCount         = $script:Config.DefaultCpuCount,
        [int]$CpuMax           = $script:Config.DefaultCpuMax,
        [int]$CpuReserve       = $script:Config.DefaultCpuReserve,
        [int]$MemoryStartupMB  = $script:Config.DefaultMemoryMB,
        [bool]$DynamicMemory   = $true,
        [int]$MemoryMinMB      = 512,
        [int]$MemoryMaxMB      = 1048576,
        [string]$SwitchName    = $script:Config.DefaultSwitch,
        [string]$MacAddress    = '',
        [string]$BaseVhdxPath  = $script:Config.TemplateVhdx,
        [int]$ResolutionX      = $script:Config.DefaultResolutionX,
        [int]$ResolutionY      = $script:Config.DefaultResolutionY,
        [bool]$EnableGpuP      = $true,
        [bool]$AutoStart       = $false,
        [bool]$OverwriteOrphanDisk = $false,
        [switch]$SkipTemplateSync
    )

    $logs     = [System.Collections.Generic.List[string]]::new()
    $warnings = [System.Collections.Generic.List[string]]::new()

    # 1. Validate inputs
    $Name = $Name.Trim()
    if ([string]::IsNullOrWhiteSpace($Name)) {
        return New-OpResult -Success $false -Message 'VM name cannot be empty.'
    }
    $invalidChars = [System.IO.Path]::GetInvalidFileNameChars()
    if ($Name.IndexOfAny($invalidChars) -ge 0) {
        return New-OpResult -Success $false -Message "VM name '$Name' contains invalid characters."
    }

    try {
        Import-Module Hyper-V -ErrorAction Stop
        # Verify Hyper-V access up front (fails cleanly if non-admin or vmms stopped)
        $allVms = @(Get-VM -ErrorAction Stop)
    } catch {
        return New-OpResult -Success $false -Message "Cannot access Hyper-V (run as Administrator): $($_.Exception.Message)"
    }

    # Check duplicate VM name (case-insensitive)
    if (@($allVms | Where-Object { $_.Name -ieq $Name }).Count -gt 0) {
        return New-OpResult -Success $false -Message "A VM named '$Name' already exists in Hyper-V."
    }

    # Validate CPU
    $maxHostCpus = [Environment]::ProcessorCount
    if ($CpuCount -lt 1 -or $CpuCount -gt $maxHostCpus) {
        return New-OpResult -Success $false -Message "CPU count must be between 1 and $maxHostCpus (host logical CPUs)."
    }
    if ($CpuMax -lt 1 -or $CpuMax -gt 100) {
        return New-OpResult -Success $false -Message 'CPU Max % must be between 1 and 100.'
    }
    if ($CpuReserve -lt 0 -or $CpuReserve -gt $CpuMax) {
        return New-OpResult -Success $false -Message "CPU Reserve % ($CpuReserve) must be between 0 and CPU Max % ($CpuMax)."
    }

    # Validate & align Memory
    $MemoryStartupMB = Align-VmMemoryMB $MemoryStartupMB
    $MemoryMinMB     = Align-VmMemoryMB ([math]::Min($MemoryMinMB, $MemoryStartupMB))
    $MemoryMaxMB     = Align-VmMemoryMB ([math]::Max($MemoryMaxMB, $MemoryStartupMB))

    # Validate Switch
    $switches    = @(Get-VMSwitch -ErrorAction SilentlyContinue)
    $switchNames = @($switches | ForEach-Object { $_.Name })
    if (-not ($switchNames -contains $SwitchName)) {
        $availStr = if ($switchNames.Count -gt 0) { $switchNames -join ', ' } else { '(none)' }
        return New-OpResult -Success $false -Message "Virtual switch '$SwitchName' not found. Available: $availStr"
    }

    # Validate / allocate MAC
    if ([string]::IsNullOrWhiteSpace($MacAddress)) {
        $prefIdx = 1
        if ($Name -match '-(\d+)$') {
            $parsedPref = 0
            if ([int]::TryParse($matches[1], [ref]$parsedPref) -and $parsedPref -gt 0) { $prefIdx = $parsedPref }
        }
        $MacAddress = Get-NextAvailableMac -PreferredIndex $prefIdx
    } else {
        if (-not (Test-ValidStaticMac $MacAddress)) {
            return New-OpResult -Success $false -Message "Invalid static unicast MAC address: '$MacAddress'."
        }
        $MacAddress = Format-NormalizedMac $MacAddress
        $usedMacs = Get-UsedMacAddresses
        if ($usedMacs.Contains($MacAddress)) {
            return New-OpResult -Success $false -Message "MAC address '$MacAddress' is already in use by another VM."
        }
    }

    # Ensure Base VHDX exists (auto-create Template from Origin if needed)
    if (-not $SkipTemplateSync -and (Format-NormalizedPath $BaseVhdxPath) -ieq (Format-NormalizedPath $script:Config.TemplateVhdx)) {
        $tplRes = Ensure-TemplateVhdxReady -AllowAutoCreateFromOrigin
        if (-not $tplRes.Success) { return $tplRes }
        [void]$logs.Add($tplRes.Message)
    } elseif (-not (Test-Path -LiteralPath $BaseVhdxPath)) {
        return New-OpResult -Success $false -Message "Base VHDX not found: $BaseVhdxPath"
    }

    # Ensure DisksDir exists
    $vmPath       = $script:Config.DisksDir
    $diffDiskPath = Join-Path $vmPath "$Name.vhdx"
    New-Item -Path $vmPath -ItemType Directory -Force | Out-Null

    # Check if diffDiskPath already exists
    if (Test-Path -LiteralPath $diffDiskPath) {
        $protected = Get-ProtectedVhdxReason -VhdxPath $diffDiskPath
        if ($protected) {
            return New-OpResult -Success $false -Message "Cannot overwrite '$diffDiskPath': $protected."
        }
        if (-not $OverwriteOrphanDisk) {
            return New-OpResult -Success $false -Message "Differencing disk '$diffDiskPath' already exists (orphaned). Use Relink or enable overwrite."
        }
        try {
            Remove-Item -LiteralPath $diffDiskPath -Force -ErrorAction Stop
            [void]$logs.Add("Removed existing orphaned disk: $diffDiskPath")
        } catch {
            return New-OpResult -Success $false -Message "Failed to remove existing disk '$diffDiskPath': $($_.Exception.Message)"
        }
    }

    # 2. Transactional creation with rollback on failure
    $createdVhd         = $false
    $createdVm          = $null
    $vmFolder           = Join-Path $vmPath $Name
    $vmFolderPreExisted = Test-Path -LiteralPath $vmFolder

    try {
        [void]$logs.Add("Creating differencing disk: $diffDiskPath")
        New-VHD -Path $diffDiskPath -ParentPath $BaseVhdxPath -Differencing -ErrorAction Stop | Out-Null
        $createdVhd = $true

        [void]$logs.Add("Creating Generation 2 VM: $Name")
        $createdVm = New-VM -Name $Name -MemoryStartupBytes ([int64]$MemoryStartupMB * 1MB) -Generation 2 -Path $vmPath -SwitchName $SwitchName -ErrorAction Stop

        if ($DynamicMemory) {
            Set-VMMemory -VM $createdVm -DynamicMemoryEnabled $true `
                -MinimumBytes ([int64]$MemoryMinMB * 1MB) `
                -StartupBytes ([int64]$MemoryStartupMB * 1MB) `
                -MaximumBytes ([int64]$MemoryMaxMB * 1MB) -ErrorAction Stop
        } else {
            Set-VMMemory -VM $createdVm -DynamicMemoryEnabled $false `
                -StartupBytes ([int64]$MemoryStartupMB * 1MB) -ErrorAction Stop
        }

        Set-VMVideo -VM $createdVm -HorizontalResolution $ResolutionX -VerticalResolution $ResolutionY -ResolutionType Maximum -ErrorAction Stop
        Set-VMProcessor -VM $createdVm -Count $CpuCount -Maximum $CpuMax -Reserve $CpuReserve -ErrorAction Stop
        Add-VMHardDiskDrive -VM $createdVm -Path $diffDiskPath -ErrorAction Stop
        Set-VMNetworkAdapter -VM $createdVm -StaticMacAddress $MacAddress -ErrorAction Stop
        Set-VM -VM $createdVm -CheckpointType Disabled -AutomaticStartAction Nothing -AutomaticStopAction ShutDown -ErrorAction Stop

        if ($EnableGpuP) {
            $gpuRes = Set-VmGpuPassthrough -VMId $createdVm.Id -Enable $true
            if (-not $gpuRes.Success) {
                [void]$warnings.Add("GPU-P not enabled: $($gpuRes.Message)")
            } else {
                [void]$logs.Add('Configured GPU-P passthrough.')
            }
        }

        if ($AutoStart) {
            Start-VM -VM $createdVm -ErrorAction Stop
            [void]$logs.Add("Started '$Name'.")
        }

        return New-OpResult -Success $true -Message "Created '$Name' ($CpuCount vCPU, ${MemoryStartupMB}MB RAM, MAC $MacAddress)." -Data $createdVm.Id -Warnings $warnings.ToArray() -Logs $logs.ToArray()
    } catch {
        $errMsg = $_.Exception.Message
        # Rollback partial resources
        if ($createdVm) {
            try { Remove-VM -VM $createdVm -Force -ErrorAction SilentlyContinue } catch { }
            if (Test-Path -LiteralPath $vmFolder) {
                if (-not $vmFolderPreExisted) {
                    try { Remove-Item -LiteralPath $vmFolder -Recurse -Force -ErrorAction SilentlyContinue } catch { }
                } else {
                    $rem = @(Get-ChildItem -LiteralPath $vmFolder -Force -ErrorAction SilentlyContinue)
                    if ($rem.Count -eq 0) {
                        try { Remove-Item -LiteralPath $vmFolder -Force -ErrorAction SilentlyContinue } catch { }
                    }
                }
            }
        }
        if ($createdVhd -and (Test-Path -LiteralPath $diffDiskPath)) {
            try { Remove-Item -LiteralPath $diffDiskPath -Force -ErrorAction SilentlyContinue } catch { }
        }
        return New-OpResult -Success $false -Message "Failed to create '$Name' (rolled back): $errMsg" -Logs $logs.ToArray()
    }
}

function Get-VmDeletionPlan {
    <#
    .SYNOPSIS
        Returns a preview of what will be deleted vs protected when deleting a VM.
    #>
    param([Parameter(Mandatory)][guid]$VMId)
    try {
        Import-Module Hyper-V -ErrorAction Stop
        $vm = Get-VM -Id $VMId -ErrorAction Stop
    } catch {
        return New-OpResult -Success $false -Message "VM not found: $($_.Exception.Message)"
    }

    $deletable = [System.Collections.Generic.List[string]]::new()
    $protected = [System.Collections.Generic.List[object]]::new()

    foreach ($d in @(Get-VMHardDiskDrive -VM $vm -ErrorAction SilentlyContinue)) {
        if ([string]::IsNullOrWhiteSpace($d.Path)) { continue }
        $reason = Get-ProtectedVhdxReason -VhdxPath $d.Path -ExcludeVmId $vm.Id
        if ($reason) {
            [void]$protected.Add([pscustomobject]@{ Path = $d.Path; Reason = $reason })
        } elseif (Test-Path -LiteralPath $d.Path) {
            [void]$deletable.Add($d.Path)
        }
    }

    return New-OpResult -Success $true -Message 'Deletion plan ready.' -Data ([pscustomobject]@{
        VMId           = $vm.Id
        VMName         = $vm.Name
        State          = $vm.State.ToString()
        DeletableDisks = @($deletable)
        ProtectedDisks = @($protected)
    })
}

function Remove-ManagedVm {
    param(
        [Parameter(Mandatory)][guid]$VMId,
        [bool]$DeleteDisks = $true
    )

    $logs     = [System.Collections.Generic.List[string]]::new()
    $warnings = [System.Collections.Generic.List[string]]::new()

    try {
        Import-Module Hyper-V -ErrorAction Stop
        $vm = Get-VM -Id $VMId -ErrorAction Stop
    } catch {
        return New-OpResult -Success $false -Message "VM not found: $($_.Exception.Message)"
    }

    $vmName = $vm.Name
    $vmPath = $vm.Path
    $vmMac  = ''
    try {
        $nic0 = Get-VMNetworkAdapter -VM $vm -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($nic0) { $vmMac = Format-NormalizedMac $nic0.MacAddress }
    } catch { }

    # Compute deletion plan BEFORE removing VM
    $planRes = Get-VmDeletionPlan -VMId $VMId
    if (-not $planRes.Success) { return $planRes }
    $plan = $planRes.Data

    foreach ($p in $plan.ProtectedDisks) {
        [void]$warnings.Add("Skipped protected disk '$($p.Path)' ($($p.Reason))")
    }

    # 1. Ensure VM is Off
    try {
        if ($vm.State -eq 'Saved') {
            Remove-VMSavedState -VM $vm -ErrorAction Stop
            [void]$logs.Add("Cleared saved state for '$vmName'.")
        } elseif ($vm.State -ne 'Off') {
            Stop-VM -VM $vm -TurnOff -Force -ErrorAction Stop
            [void]$logs.Add("Turned off '$vmName'.")
        }

        # Wait up to 15s for VM state to settle to Off
        $deadline = (Get-Date).AddSeconds(15)
        $curVm = Get-VM -Id $VMId -ErrorAction SilentlyContinue
        while ($null -ne $curVm -and $curVm.State -ne 'Off' -and (Get-Date) -lt $deadline) {
            Start-Sleep -Milliseconds 300
            $curVm = Get-VM -Id $VMId -ErrorAction SilentlyContinue
        }
    } catch {
        return New-OpResult -Success $false -Message "Failed to stop '$vmName' before deletion: $($_.Exception.Message)"
    }

    # 2. Remove VM registration
    try {
        Remove-VM -VM $vm -Force -ErrorAction Stop
        [void]$logs.Add("Removed VM '$vmName' from Hyper-V.")
    } catch {
        return New-OpResult -Success $false -Message "Failed to remove VM '$vmName': $($_.Exception.Message)"
    }

    # 3. Delete deletable differencing disks (with brief retry for vmwp.exe lock release)
    if ($DeleteDisks) {
        foreach ($diskPath in $plan.DeletableDisks) {
            $deleted = $false
            for ($attempt = 1; $attempt -le 6; $attempt++) {
                if (-not (Test-Path -LiteralPath $diskPath)) { $deleted = $true; break }
                try {
                    Remove-Item -LiteralPath $diskPath -Force -ErrorAction Stop
                    $deleted = $true
                    [void]$logs.Add("Deleted VHDX: $diskPath")
                    break
                } catch {
                    if ($attempt -lt 6) { Start-Sleep -Milliseconds 500 }
                    else { [void]$warnings.Add("Could not delete '$diskPath': $($_.Exception.Message)") }
                }
            }
        }
    }

    # 4. Clean up empty VM folder inside DisksDir
    $candidateFolder = Join-Path $script:Config.DisksDir $vmName
    if (Test-Path -LiteralPath $candidateFolder -PathType Container) {
        $remaining = @(Get-ChildItem -LiteralPath $candidateFolder -Force -ErrorAction SilentlyContinue)
        if ($remaining.Count -eq 0) {
            Remove-Item -LiteralPath $candidateFolder -Force -ErrorAction SilentlyContinue
            [void]$logs.Add("Removed empty VM folder: $candidateFolder")
        }
    }

    # 5. Clean up any stale Parsec .waiting indicator for this VM in VMChannel
    #    (only if no remaining VM in Hyper-V still claims the same .waiting file)
    try {
        $waitMap = Get-ParsecWaitingMap
        if ($waitMap.Count -gt 0) {
            $delDiskPaths = @($plan.DeletableDisks) + @($plan.ProtectedDisks | ForEach-Object { $_.Path })
            $isManaged    = ($vmName -like "$($script:Config.BaseName)-*") -and (-not (Test-IsOriginVmObject -VmName $vmName -DiskPaths $delDiskPaths))
            $staleWait    = Find-VmParsecWaitingInfo -WaitingMap $waitMap -VmName $vmName -GuestHostName '' -MacAddress $vmMac -IsManaged $isManaged -VmState 'Running'
            if ($staleWait -and $staleWait.FullPath -and (Test-Path -LiteralPath $staleWait.FullPath)) {
                $claimedByOther = $false
                foreach ($otherVm in @(Get-VM -ErrorAction Stop)) {
                    $oMac = ''
                    try {
                        $oNic = Get-VMNetworkAdapter -VM $otherVm -ErrorAction SilentlyContinue | Select-Object -First 1
                        if ($oNic) { $oMac = Format-NormalizedMac $oNic.MacAddress }
                    } catch { }
                    $oDisks   = @(Get-VMHardDiskDrive -VM $otherVm -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Path)
                    $oManaged = ($otherVm.Name -like "$($script:Config.BaseName)-*") -and (-not (Test-IsOriginVmObject -VmName $otherVm.Name -DiskPaths $oDisks))
                    $oWait    = Find-VmParsecWaitingInfo -WaitingMap $waitMap -VmName $otherVm.Name -GuestHostName '' -MacAddress $oMac -IsManaged $oManaged -VmState 'Running'
                    if ($oWait -and ($oWait.FullPath -ieq $staleWait.FullPath)) {
                        $claimedByOther = $true
                        break
                    }
                }
                if (-not $claimedByOther) {
                    Remove-Item -LiteralPath $staleWait.FullPath -Force -ErrorAction SilentlyContinue
                    [void]$logs.Add("Removed stale Parsec indicator: $($staleWait.File)")
                }
            }
        }
    } catch { }

    return New-OpResult -Success $true -Message "Deleted '$vmName'." -Warnings $warnings.ToArray() -Logs $logs.ToArray()
}

function Get-OrphanedVhdxDisks {
    if (-not (Test-Path -LiteralPath $script:Config.DisksDir)) {
        return New-OpResult -Success $true -Message 'Disks folder does not exist yet.' -Data @()
    }

    $attached = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    try {
        Import-Module Hyper-V -ErrorAction Stop
        foreach ($vm in @(Get-VM -ErrorAction Stop)) {
            foreach ($d in @(Get-VMHardDiskDrive -VM $vm -ErrorAction SilentlyContinue)) {
                if ($d.Path) { [void]$attached.Add((Format-NormalizedPath $d.Path)) }
            }
        }
    } catch {
        return New-OpResult -Success $false -Message "Unable to query Hyper-V (run as Administrator): $($_.Exception.Message)" -Data @()
    }

    $orphans = [System.Collections.Generic.List[object]]::new()
    foreach ($f in @(Get-ChildItem -LiteralPath $script:Config.DisksDir -Filter '*.vhdx' -File -ErrorAction SilentlyContinue | Sort-Object Name)) {
        $norm = Format-NormalizedPath $f.FullName
        if ($attached.Contains($norm)) { continue }

        $parentPath   = ''
        $parentExists = $false
        $vhdType      = 'Unknown'
        try {
            $vhd = Get-VHD -Path $norm -ErrorAction Stop
            $vhdType = $vhd.VhdType.ToString()
            if ($vhd.ParentPath) {
                $parentPath   = $vhd.ParentPath
                $parentExists = Test-Path -LiteralPath $parentPath
            } else {
                $parentExists = $true
            }
        } catch {
            $vhdType      = 'Unreadable/Locked'
            $parentExists = $false
        }

        [void]$orphans.Add([pscustomobject]@{
            Name          = [System.IO.Path]::GetFileNameWithoutExtension($f.Name)
            FileName      = $f.Name
            Path          = $norm
            SizeGB        = [math]::Round($f.Length / 1GB, 2)
            VhdType       = $vhdType
            ParentPath    = $parentPath
            ParentExists  = $parentExists
            LastWriteTime = $f.LastWriteTime
        })
    }

    return New-OpResult -Success $true -Message "Found $($orphans.Count) orphaned disk(s)." -Data @($orphans)
}

function Invoke-RelinkVhdx {
    param(
        [Parameter(Mandatory)][string]$VhdxPath,
        [string]$VmName           = '',
        [int]$CpuCount            = $script:Config.DefaultCpuCount,
        [int]$CpuMax              = $script:Config.DefaultCpuMax,
        [int]$CpuReserve          = $script:Config.DefaultCpuReserve,
        [int]$MemoryStartupMB     = $script:Config.DefaultMemoryMB,
        [string]$SwitchName       = $script:Config.DefaultSwitch,
        [string]$MacAddress       = '',
        [bool]$EnableGpuP         = $true
    )

    if (-not (Test-Path -LiteralPath $VhdxPath)) {
        return New-OpResult -Success $false -Message "VHDX not found: $VhdxPath"
    }
    if ([string]::IsNullOrWhiteSpace($VmName)) {
        $VmName = [System.IO.Path]::GetFileNameWithoutExtension($VhdxPath)
    }

    try {
        Import-Module Hyper-V -ErrorAction Stop
        $allVms = @(Get-VM -ErrorAction Stop)
    } catch {
        return New-OpResult -Success $false -Message "Cannot access Hyper-V (run as Administrator): $($_.Exception.Message)"
    }

    if (@($allVms | Where-Object { $_.Name -ieq $VmName }).Count -gt 0) {
        return New-OpResult -Success $false -Message "A VM named '$VmName' already exists in Hyper-V."
    }

    # Check parent integrity if differencing
    try {
        $vhd = Get-VHD -Path $VhdxPath -ErrorAction Stop
        if ($vhd.ParentPath -and -not (Test-Path -LiteralPath $vhd.ParentPath)) {
            return New-OpResult -Success $false -Message "Cannot relink '$VmName': missing parent VHDX '$($vhd.ParentPath)'."
        }
    } catch {
        return New-OpResult -Success $false -Message "Cannot inspect VHDX '$VhdxPath': $($_.Exception.Message)"
    }

    if ([string]::IsNullOrWhiteSpace($MacAddress)) {
        $prefIdx = 1
        if ($VmName -match '-(\d+)$') {
            $parsedPref = 0
            if ([int]::TryParse($matches[1], [ref]$parsedPref) -and $parsedPref -gt 0) { $prefIdx = $parsedPref }
        }
        $mac = Get-NextAvailableMac -PreferredIndex $prefIdx
    } else {
        if (-not (Test-ValidStaticMac $MacAddress)) {
            return New-OpResult -Success $false -Message "Invalid static unicast MAC address: '$MacAddress'."
        }
        $mac = Format-NormalizedMac $MacAddress
    }
    $memMB              = Align-VmMemoryMB $MemoryStartupMB
    $CpuCount           = [math]::Max(1, [math]::Min($CpuCount, [Environment]::ProcessorCount))
    $createdVm          = $null
    $vmFolder           = Join-Path $script:Config.DisksDir $VmName
    $vmFolderPreExisted = Test-Path -LiteralPath $vmFolder
    $warnings           = [System.Collections.Generic.List[string]]::new()

    $switches    = @(Get-VMSwitch -ErrorAction SilentlyContinue)
    $switchNames = @($switches | ForEach-Object { $_.Name })
    if ($switchNames.Count -eq 0) {
        return New-OpResult -Success $false -Message "Cannot relink '$VmName': no Hyper-V virtual switches found."
    }
    if (-not ($switchNames -contains $SwitchName)) {
        [void]$warnings.Add("Switch '$SwitchName' not found; using '$($switchNames[0])'.")
        $SwitchName = $switchNames[0]
    }

    try {
        $createdVm = New-VM -Name $VmName -MemoryStartupBytes ([int64]$memMB * 1MB) -Generation 2 -Path $script:Config.DisksDir -SwitchName $SwitchName -ErrorAction Stop
        $minMemMB = Align-VmMemoryMB ([math]::Min(512, $memMB))
        $maxMemMB = Align-VmMemoryMB ([math]::Max(1048576, $memMB))
        Set-VMMemory -VM $createdVm -DynamicMemoryEnabled $true `
            -MinimumBytes ([int64]$minMemMB * 1MB) `
            -StartupBytes ([int64]$memMB * 1MB) `
            -MaximumBytes ([int64]$maxMemMB * 1MB) -ErrorAction Stop
        Set-VMVideo -VM $createdVm -HorizontalResolution $script:Config.DefaultResolutionX -VerticalResolution $script:Config.DefaultResolutionY -ResolutionType Maximum -ErrorAction Stop
        Set-VMProcessor -VM $createdVm -Count $CpuCount -Maximum $CpuMax -Reserve $CpuReserve -ErrorAction Stop
        Add-VMHardDiskDrive -VM $createdVm -Path $VhdxPath -ErrorAction Stop
        Set-VMNetworkAdapter -VM $createdVm -StaticMacAddress $mac -ErrorAction Stop
        Set-VM -VM $createdVm -CheckpointType Disabled -AutomaticStartAction Nothing -AutomaticStopAction ShutDown -ErrorAction Stop

        if ($EnableGpuP) {
            $gpuRes = Set-VmGpuPassthrough -VMId $createdVm.Id -Enable $true
            if (-not $gpuRes.Success) { [void]$warnings.Add("GPU-P not enabled: $($gpuRes.Message)") }
        }

        return New-OpResult -Success $true -Message "Relinked '$VmName' to '$VhdxPath' (MAC $mac)." -Data $createdVm.Id -Warnings $warnings.ToArray()
    } catch {
        if ($createdVm) {
            try { Remove-VM -VM $createdVm -Force -ErrorAction SilentlyContinue } catch { }
            if (Test-Path -LiteralPath $vmFolder) {
                if (-not $vmFolderPreExisted) {
                    try { Remove-Item -LiteralPath $vmFolder -Recurse -Force -ErrorAction SilentlyContinue } catch { }
                } else {
                    $rem = @(Get-ChildItem -LiteralPath $vmFolder -Force -ErrorAction SilentlyContinue)
                    if ($rem.Count -eq 0) {
                        try { Remove-Item -LiteralPath $vmFolder -Force -ErrorAction SilentlyContinue } catch { }
                    }
                }
            }
        }
        return New-OpResult -Success $false -Message "Failed to relink '$VmName': $($_.Exception.Message)"
    }
}

function Set-VmGpuPassthrough {
    param(
        [Parameter(Mandatory)][guid]$VMId,
        [Parameter(Mandatory)][bool]$Enable
    )

    try {
        Import-Module Hyper-V -ErrorAction Stop
        $vm = Get-VM -Id $VMId -ErrorAction Stop
    } catch {
        return New-OpResult -Success $false -Message "VM not found: $($_.Exception.Message)"
    }

    if ($vm.State -ne 'Off') {
        return New-OpResult -Success $false -Message "VM '$($vm.Name)' must be Off to modify GPU-P (currently $($vm.State))."
    }

    try {
        if ($Enable) {
            $hostGpus = @(Get-VMHostPartitionableGpu -ErrorAction SilentlyContinue)
            if ($hostGpus.Count -eq 0) {
                return New-OpResult -Success $false -Message 'No partitionable GPU found on this host.'
            }
        }

        $existing = @(Get-VMGpuPartitionAdapter -VM $vm -ErrorAction SilentlyContinue)
        if ($existing.Count -gt 0) {
            Remove-VMGpuPartitionAdapter -VM $vm -ErrorAction Stop
        }

        if (-not $Enable) {
            return New-OpResult -Success $true -Message "Removed GPU-P adapter from '$($vm.Name)'."
        }

        Set-VM -VM $vm -GuestControlledCacheTypes $true -ErrorAction Stop
        Set-VM -VM $vm -LowMemoryMappedIoSpace $script:Config.LowMmioBytes -ErrorAction Stop
        Set-VM -VM $vm -HighMemoryMappedIoSpace $script:Config.HighMmioBytes -ErrorAction Stop
        Add-VMGpuPartitionAdapter -VM $vm -ErrorAction Stop

        return New-OpResult -Success $true -Message "Configured GPU-P passthrough on '$($vm.Name)'."
    } catch {
        return New-OpResult -Success $false -Message "GPU-P configuration failed for '$($vm.Name)': $($_.Exception.Message)"
    }
}

#endregion

#region NVIDIA Driver Staging

function Get-HostNvidiaDriverInfo {
    $repo = Join-Path $env:SystemRoot 'System32\DriverStore\FileRepository'
    if (-not (Test-Path -LiteralPath $repo)) {
        return New-OpResult -Success $false -Message 'Windows DriverStore FileRepository not found.'
    }

    $candidates = [System.Collections.Generic.List[object]]::new()
    foreach ($dir in @(Get-ChildItem -LiteralPath $repo -Directory -ErrorAction SilentlyContinue)) {
        $inf = Get-ChildItem -LiteralPath $dir.FullName -Filter '*.inf' -File -ErrorAction SilentlyContinue | Select-Object -First 1
        if (-not $inf) { continue }
        $head = (Get-Content -LiteralPath $inf.FullName -TotalCount 30 -ErrorAction SilentlyContinue) -join "`n"
        if ($head -notmatch 'NVIDIA' -or $head -notmatch '(?m)^\s*Class\s*=\s*Display') { continue }

        $ver = [version]'0.0'
        if ($head -match '(?m)^\s*DriverVer\s*=\s*[0-9/.-]+\s*,\s*([0-9]+(?:\.[0-9]+){1,3})') {
            try { $ver = [version]$matches[1] } catch { $ver = [version]'0.0' }
        }
        [void]$candidates.Add([pscustomobject]@{
            Package = $dir.Name
            Folder  = $dir.FullName
            InfName = $inf.Name
            InfPath = $inf.FullName
            Version = $ver
        })
    }

    $newest = $candidates | Sort-Object Version | Select-Object -Last 1
    if (-not $newest) {
        return New-OpResult -Success $false -Message 'No NVIDIA Display driver package found in the host DriverStore.'
    }

    return New-OpResult -Success $true -Message "Found NVIDIA driver $($newest.Package) (v$($newest.Version))." -Data $newest
}

function Invoke-StageNvidiaDriver {
    param(
        [Parameter(Mandatory)][string]$VhdxPath,
        [switch]$DryRun
    )

    $logs     = [System.Collections.Generic.List[string]]::new()
    $warnings = [System.Collections.Generic.List[string]]::new()

    if (-not (Test-Path -LiteralPath $VhdxPath)) {
        return New-OpResult -Success $false -Message "Target VHDX not found: $VhdxPath"
    }

    $drvRes = Get-HostNvidiaDriverInfo
    if (-not $drvRes.Success) { return $drvRes }
    $drv = $drvRes.Data

    $guestPath   = "C:\Windows\System32\HostDriverStore\FileRepository\$($drv.Package)"
    $installCmd  = "pnputil /add-driver $guestPath\$($drv.InfName) /install"
    [void]$logs.Add("Package : $($drv.Package) (v$($drv.Version))")
    [void]$logs.Add("Target  : $VhdxPath")
    [void]$logs.Add("Guest   : $guestPath")

    # Safety check 1, 2 & 3 (fail closed if Hyper-V cannot be queried!)
    try {
        $allDeps = @(Get-VhdxDependentVms -VhdxPath $VhdxPath -ThrowOnError)
        $activeDeps = @($allDeps | Where-Object { $_.State -ne 'Off' })
        if ($activeDeps.Count -gt 0) {
            $names = ($activeDeps | ForEach-Object { "$($_.VMName) [$($_.State)]" }) -join ', '
            return New-OpResult -Success $false -Message "Stop these VMs first (they use this VHDX): $names" -Logs $logs.ToArray()
        }

        $indirectDeps = @($allDeps | Where-Object { -not $_.IsDirect })
        if ($indirectDeps.Count -gt 0) {
            $names = ($indirectDeps | ForEach-Object { $_.VMName }) -join ', '
            return New-OpResult -Success $false -Message "Refused: '$VhdxPath' is a parent disk for VM(s) ($names). Modifying a parent VHDX corrupts its children/checkpoints." -Logs $logs.ToArray()
        }

        $childDisks = @(Get-VhdxChildDisksInFolder -ParentVhdxPath $VhdxPath -ThrowOnUnreadable)
        if ($childDisks.Count -gt 0) {
            $origLeaf = Split-Path -Leaf $script:Config.OriginVhdx
            return New-OpResult -Success $false -Message "Refused: '$VhdxPath' is the parent of $($childDisks.Count) differencing disk(s). Modifying a parent VHDX corrupts its children. Stage into $origLeaf or an individual VM's VHDX instead." -Logs $logs.ToArray()
        }
    } catch {
        return New-OpResult -Success $false -Message "Refused (cannot verify Hyper-V dependencies — run as Administrator): $($_.Exception.Message)" -Logs $logs.ToArray()
    }

    if ($DryRun) {
        [void]$logs.Add("DryRun: no VHDX mounted, nothing copied.")
        [void]$logs.Add("Guest install cmd: $installCmd")
        return New-OpResult -Success $true -Message "DryRun OK: $($drv.Package) (v$($drv.Version)) ready to stage." -Logs $logs.ToArray()
    }

    $mountDir = Join-Path $env:TEMP ('gpu_vhdx_mount_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    $mountedVhd = $null
    $mountedPart = $null

    try {
        Import-Module Hyper-V -ErrorAction Stop
        New-Item -ItemType Directory -Path $mountDir -Force | Out-Null

        $mountedVhd = Mount-VHD -Path $VhdxPath -PassThru -NoDriveLetter -ErrorAction Stop
        $parts = @(Get-Partition -DiskNumber $mountedVhd.Number -ErrorAction Stop | Where-Object { $_.Size -gt 1GB })

        foreach ($p in $parts) {
            try {
                Add-PartitionAccessPath -DiskNumber $mountedVhd.Number -PartitionNumber $p.PartitionNumber -AccessPath $mountDir -ErrorAction Stop
                if (Test-Path -LiteralPath (Join-Path $mountDir 'Windows\System32\cmd.exe')) {
                    $mountedPart = $p
                    break
                }
                Remove-PartitionAccessPath -DiskNumber $mountedVhd.Number -PartitionNumber $p.PartitionNumber -AccessPath $mountDir -ErrorAction SilentlyContinue
            } catch {
                Remove-PartitionAccessPath -DiskNumber $mountedVhd.Number -PartitionNumber $p.PartitionNumber -AccessPath $mountDir -ErrorAction SilentlyContinue
            }
        }

        if (-not $mountedPart) {
            throw 'No Windows partition found inside the VHDX (BitLocker or recovery-only disk?).'
        }

        $destDir = Join-Path $mountDir "Windows\System32\HostDriverStore\FileRepository\$($drv.Package)"
        & robocopy $drv.Folder $destDir /E /MIR /NFL /NDL /NJH /NJS /NP /MT:16 | Out-Null
        if ($LASTEXITCODE -ge 8) {
            throw "robocopy failed with exit code $LASTEXITCODE."
        }

        [void]$logs.Add("Staged  : $guestPath")
        [void]$logs.Add("Install : $installCmd")
        return New-OpResult -Success $true -Message "Staged NVIDIA v$($drv.Version) into $(Split-Path -Leaf $VhdxPath)." -Data $installCmd -Logs $logs.ToArray()
    } catch {
        return New-OpResult -Success $false -Message "Driver staging failed: $($_.Exception.Message)" -Logs $logs.ToArray()
    } finally {
        if ($mountedPart -and $mountedVhd) {
            Remove-PartitionAccessPath -DiskNumber $mountedVhd.Number -PartitionNumber $mountedPart.PartitionNumber -AccessPath $mountDir -ErrorAction SilentlyContinue
        }
        if ($mountedVhd) {
            Dismount-VHD -Path $VhdxPath -ErrorAction SilentlyContinue
        }
        if (Test-Path -LiteralPath $mountDir) {
            Remove-Item -LiteralPath $mountDir -Force -ErrorAction SilentlyContinue
        }
    }
}

#endregion

#region Wi-Fi Parsec Optimization & Reset

function Get-HostNetworkAdapters {
    try {
        $all = @(Get-NetAdapter -ErrorAction Stop | Where-Object { $_.Status -ne 'Not Present' })
        # Sort Wi-Fi / wireless adapters first
        $sorted = $all | Sort-Object -Property @{
            Expression = {
                if ($_.Name -ieq 'WiFi' -or $_.Name -ieq 'Wi-Fi') { 0 }
                elseif ($_.InterfaceDescription -match 'Wi-?Fi|Wireless|802\.11') { 1 }
                else { 2 }
            }
        }, Name
        return @($sorted | ForEach-Object {
            [pscustomobject]@{
                Name        = $_.Name
                Description = $_.InterfaceDescription
                Status      = $_.Status
                LinkSpeed   = $_.LinkSpeed
            }
        })
    } catch {
        return @()
    }
}

function Get-PrimaryWifiAdapterName {
    $adapters = @(Get-HostNetworkAdapters)
    $exact = $adapters | Where-Object { $_.Name -ieq 'WiFi' -or $_.Name -ieq 'Wi-Fi' } | Select-Object -First 1
    if ($exact) { return $exact.Name }
    $wireless = $adapters | Where-Object { $_.Description -match 'Wi-?Fi|Wireless|802\.11' } | Select-Object -First 1
    if ($wireless) { return $wireless.Name }
    return $null
}

function Get-WifiParsecStatus {
    param([string]$AdapterName = 'WiFi')

    $lines = [System.Collections.Generic.List[string]]::new()
    $adapter = Get-NetAdapter -Name $AdapterName -ErrorAction SilentlyContinue
    if (-not $adapter) {
        return New-OpResult -Success $false -Message "Network adapter '$AdapterName' not found."
    }

    [void]$lines.Add("=== Adapter: $($adapter.Name) ($($adapter.InterfaceDescription)) ===")
    [void]$lines.Add("Status / Link Speed : $($adapter.Status) | $($adapter.LinkSpeed)")
    [void]$lines.Add('')
    [void]$lines.Add('=== Advanced Adapter Properties ===')

    $keywords = @('MIMOPowerSaveMode','*PacketCoalescing','*RscIPv4','*RscIPv6','RoamAggressiveness','RoamingPreferredBandType')
    $existing = @(Get-NetAdapterAdvancedProperty -Name $AdapterName -ErrorAction SilentlyContinue)
    foreach ($kw in $keywords) {
        $p = $existing | Where-Object { $_.RegistryKeyword -ieq $kw } | Select-Object -First 1
        if ($p) {
            [void]$lines.Add(("{0,-26} : {1}" -f $kw, $p.DisplayValue))
        } else {
            [void]$lines.Add(("{0,-26} : (Not supported by this adapter)" -f $kw))
        }
    }

    [void]$lines.Add('')
    [void]$lines.Add('=== Windows Network Stack (Instant Settings) ===')
    try {
        $uroOut = (& netsh int udp show global 2>$null) -join "`n"
        $uroLine = ($uroOut -split "`n" | Where-Object { $_ -match 'Receive Offload|URO' } | Select-Object -First 1)
        if ($uroLine) { [void]$lines.Add("UDP Receive Offload (URO)  : $($uroLine.Trim())") }
    } catch { }

    return New-OpResult -Success $true -Message "Loaded Wi-Fi status for '$AdapterName'." -Data $lines.ToArray()
}

function Test-WifiParsecOptimized {
    <#
    .SYNOPSIS
        Returns $true if all supported Parsec adapter properties AND UDP URO are already in the optimized state
        (so startup can skip Restart-NetAdapter and avoid cutting Wi-Fi).
    #>
    param([string]$AdapterName = 'WiFi')

    $adapter = Get-NetAdapter -Name $AdapterName -ErrorAction SilentlyContinue
    if (-not $adapter) { return $false }

    $expected = @(
        @{ Keyword = 'MIMOPowerSaveMode';        Value = 'No SMPS' },
        @{ Keyword = '*PacketCoalescing';        Value = 'Disabled' },
        @{ Keyword = '*RscIPv4';                 Value = 'Disabled' },
        @{ Keyword = '*RscIPv6';                 Value = 'Disabled' },
        @{ Keyword = 'RoamAggressiveness';       Value = '1. Lowest' },
        @{ Keyword = 'RoamingPreferredBandType'; Value = '3. Prefer 5GHz band' }
    )

    try {
        $existing = @(Get-NetAdapterAdvancedProperty -Name $AdapterName -ErrorAction Stop)
        $checkedAny = $false
        foreach ($e in $expected) {
            $match = $existing | Where-Object { $_.RegistryKeyword -ieq $e.Keyword } | Select-Object -First 1
            if (-not $match) { continue }
            $checkedAny = $true
            if ($match.DisplayValue -ine $e.Value) { return $false }
        }
        if (-not $checkedAny) { return $false }

        $uroOut = (& netsh int udp show global 2>$null) -join "`n"
        $uroLine = ($uroOut -split "`n" | Where-Object { $_ -match 'Receive Offload|URO' } | Select-Object -First 1)
        if ($uroLine -and $uroLine -notmatch '(?i)\bdisabled\b') { return $false }

        return $true
    } catch {
        return $false
    }
}

function Invoke-WifiParsecProfile {
    param(
        [Parameter(Mandatory)][ValidateSet('Optimize','Reset')][string]$Mode,
        [string]$AdapterName = 'WiFi',
        [bool]$DisableBackgroundScan = $false
    )

    $logs     = [System.Collections.Generic.List[string]]::new()
    $warnings = [System.Collections.Generic.List[string]]::new()

    $adapter = Get-NetAdapter -Name $AdapterName -ErrorAction SilentlyContinue
    if (-not $adapter) {
        return New-OpResult -Success $false -Message "Network adapter '$AdapterName' not found."
    }

    $wlanSubgroup     = '19cbb8fa-5279-450e-9fac-8a3d5fedd0c1'
    $wlanPowerSetting = '12bbebe6-58d6-4636-95bb-3217ef867c1a'

    $props = if ($Mode -eq 'Optimize') {
        @(
            @{ Keyword = 'MIMOPowerSaveMode';        Value = 'No SMPS' },
            @{ Keyword = '*PacketCoalescing';        Value = 'Disabled' },
            @{ Keyword = '*RscIPv4';                 Value = 'Disabled' },
            @{ Keyword = '*RscIPv6';                 Value = 'Disabled' },
            @{ Keyword = 'RoamAggressiveness';       Value = '1. Lowest' },
            @{ Keyword = 'RoamingPreferredBandType'; Value = '3. Prefer 5GHz band' }
        )
    } else {
        @(
            @{ Keyword = 'MIMOPowerSaveMode';        Value = 'Auto SMPS' },
            @{ Keyword = '*PacketCoalescing';        Value = 'Enabled' },
            @{ Keyword = '*RscIPv4';                 Value = 'Enabled' },
            @{ Keyword = '*RscIPv6';                 Value = 'Enabled' },
            @{ Keyword = 'RoamAggressiveness';       Value = '3. Medium' },
            @{ Keyword = 'RoamingPreferredBandType'; Value = '1. No Preference' }
        )
    }

    try {
        $existingProps = @(Get-NetAdapterAdvancedProperty -Name $AdapterName -ErrorAction SilentlyContinue)
        foreach ($p in $props) {
            $match = $existingProps | Where-Object { $_.RegistryKeyword -ieq $p.Keyword } | Select-Object -First 1
            if (-not $match) {
                [void]$warnings.Add("Skipped unsupported adapter property '$($p.Keyword)' on '$AdapterName'.")
                continue
            }
            try {
                Set-NetAdapterAdvancedProperty -Name $AdapterName -RegistryKeyword $p.Keyword -DisplayValue $p.Value -NoRestart -ErrorAction Stop
                [void]$logs.Add("[Adapter] $($p.Keyword) -> $($p.Value)")
            } catch {
                [void]$warnings.Add("Could not set $($p.Keyword) -> $($p.Value): $($_.Exception.Message)")
            }
        }

        if ($Mode -eq 'Optimize') {
            & powercfg /setacvalueindex SCHEME_CURRENT $wlanSubgroup $wlanPowerSetting 0 | Out-Null
            & powercfg /setdcvalueindex SCHEME_CURRENT $wlanSubgroup $wlanPowerSetting 0 | Out-Null
            & powercfg /setactive SCHEME_CURRENT | Out-Null
            [void]$logs.Add('[Power] Wireless Power Saving (AC & DC) -> Maximum Performance (0)')

            & netsh int udp set global uro=disabled | Out-Null
            [void]$logs.Add('[UDP] Disabled UDP Receive Offload (URO)')

            if ($DisableBackgroundScan) {
                & netsh wlan set autoconfig enabled=no interface="$AdapterName" | Out-Null
                [void]$logs.Add('[WLAN] Disabled AutoConfig background scanning')
            }
        } else {
            & powercfg /setdcvalueindex SCHEME_CURRENT $wlanSubgroup $wlanPowerSetting 2 | Out-Null
            & powercfg /setactive SCHEME_CURRENT | Out-Null
            [void]$logs.Add('[Power] Wireless Power Saving (DC) -> Medium Power Saving (2)')

            & netsh int udp set global uro=enabled | Out-Null
            [void]$logs.Add('[UDP] Re-enabled UDP Receive Offload (URO)')

            & netsh wlan set autoconfig enabled=yes interface="$AdapterName" | Out-Null
            [void]$logs.Add('[WLAN] Re-enabled AutoConfig background scanning')
        }

        Restart-NetAdapter -Name $AdapterName -ErrorAction Stop
        [void]$logs.Add("[Adapter] Restarted '$AdapterName'.")

        $msg = if ($Mode -eq 'Optimize') {
            "Applied instant Parsec Wi-Fi optimizations on '$AdapterName'."
        } else {
            "Restored Wi-Fi & UDP defaults on '$AdapterName'."
        }
        return New-OpResult -Success $true -Message $msg -Warnings $warnings.ToArray() -Logs $logs.ToArray()
    } catch {
        return New-OpResult -Success $false -Message "Wi-Fi $Mode failed: $($_.Exception.Message)" -Warnings $warnings.ToArray() -Logs $logs.ToArray()
    }
}

function Invoke-TriggerParsecLogin {
    param(
        [string]$TriggerPath = (Join-Path $script:Config.ChannelDir 'parsec_login.trigger')
    )
    try {
        $parentDir = Split-Path -Parent $TriggerPath
        if ($parentDir -and -not (Test-Path -LiteralPath $parentDir)) {
            New-Item -Path $parentDir -ItemType Directory -Force -ErrorAction Stop | Out-Null
        }
        $stamp = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss.ff')
        [System.IO.File]::WriteAllText($TriggerPath, "$stamp`r`n", [System.Text.UTF8Encoding]::new($false))
        return New-OpResult -Success $true -Message "Triggered Parsec Login ($stamp)." -Logs @("Wrote $TriggerPath : $stamp")
    } catch {
        return New-OpResult -Success $false -Message "Parsec Login trigger failed: $($_.Exception.Message)"
    }
}

#endregion

#region Parallel Runspace Execution

function Invoke-ParallelBackendTasks {
    <#
    .SYNOPSIS
        Executes independent backend tasks concurrently using a bounded RunspacePool (no UI host contention).
        Each task is a hashtable: @{ Key = '...'; Label = '...'; ScriptBlock = { param($Arg) ... }; Argument = $arg }
        OnTaskComplete runs on the calling (main UI) thread as each task completes: ($entry, $doneCount, $totalCount).
        Returns an ordered array of @{ Key; Label; Result; Error } objects matching input order.
    #>
    param(
        [Parameter(Mandatory)][object[]]$Tasks,
        [int]$ThrottleLimit = 6,
        [scriptblock]$OnTaskComplete = $null
    )

    $total = $Tasks.Count
    if ($total -eq 0) { return ,@() }

    $maxThreads = [math]::Max(1, [math]::Min($ThrottleLimit, $total))
    $iss  = [System.Management.Automation.Runspaces.InitialSessionState]::CreateDefault()
    $pool = [runspacefactory]::CreateRunspacePool($iss)
    [void]$pool.SetMinRunspaces(1)
    [void]$pool.SetMaxRunspaces($maxThreads)
    $pool.ApartmentState = [System.Threading.ApartmentState]::MTA
    $pool.ThreadOptions  = [System.Management.Automation.Runspaces.PSThreadOptions]::ReuseThread
    $pool.Open()

    $jobs    = [System.Collections.Generic.List[object]]::new()
    $results = [object[]]::new($total)

    try {
        for ($i = 0; $i -lt $total; $i++) {
            $t  = $Tasks[$i]
            $ps = [powershell]::Create()
            $ps.RunspacePool = $pool
            [void]$ps.AddScript({
                param([string]$BackendPath, [string]$ScriptText, [object]$Arg)
                $global:ProgressPreference = 'SilentlyContinue'
                Set-StrictMode -Version Latest
                try {
                    if (-not (Get-Command New-OpResult -ErrorAction SilentlyContinue)) {
                        . $BackendPath
                    }
                    $sb = [scriptblock]::Create($ScriptText)
                    & $sb $Arg
                } catch {
                    [pscustomobject]@{ __WorkerException = $_.Exception.Message }
                }
            }).AddArgument($script:BackendScriptPath).AddArgument($t.ScriptBlock.ToString()).AddArgument($t.Argument)

            [void]$jobs.Add([pscustomobject]@{
                Index     = $i
                Key       = if ($t.ContainsKey('Key'))   { [string]$t['Key'] }   else { "$i" }
                Label     = if ($t.ContainsKey('Label')) { [string]$t['Label'] } else { "Task $($i + 1)" }
                PS        = $ps
                Handle    = $ps.BeginInvoke()
                Completed = $false
            })
        }

        $doneCount = 0
        while ($doneCount -lt $total) {
            $progressed = $false
            foreach ($j in $jobs) {
                if ($j.Completed -or -not $j.Handle.IsCompleted) { continue }
                $j.Completed = $true
                $doneCount++
                $progressed = $true

                $outVal = $null
                $errMsg = ''
                try {
                    $rawOut = $j.PS.EndInvoke($j.Handle)
                    if ($null -ne $rawOut -and $rawOut.Count -gt 0) {
                        $outVal = if ($rawOut.Count -eq 1) { $rawOut[0] } else { @($rawOut) }
                    }
                    if ($null -ne $outVal -and $outVal -is [pscustomobject] -and $outVal.PSObject.Properties['__WorkerException']) {
                        $errMsg = [string]$outVal.__WorkerException
                        $outVal = $null
                    } elseif ($null -eq $outVal -and $j.PS.HadErrors -and $j.PS.Streams.Error.Count -gt 0) {
                        $errMsg = ($j.PS.Streams.Error | ForEach-Object { $_.ToString() }) -join '; '
                    }
                } catch {
                    $errMsg = $_.Exception.Message
                } finally {
                    try { $j.PS.Dispose() } catch { }
                }

                $entry = [pscustomobject]@{
                    Key    = $j.Key
                    Label  = $j.Label
                    Result = $outVal
                    Error  = $errMsg
                }
                $results[$j.Index] = $entry

                if ($null -ne $OnTaskComplete) {
                    try { & $OnTaskComplete $entry $doneCount $total } catch { }
                }
            }
            if (-not $progressed) {
                Start-Sleep -Milliseconds 40
            }
        }
    } finally {
        foreach ($j in $jobs) {
            if (-not $j.Completed) {
                try { $j.PS.Stop() } catch { }
                try { $j.PS.Dispose() } catch { }
            }
        }
        try { $pool.Close() } catch { }
        try { $pool.Dispose() } catch { }
    }

    return ,@($results)
}

#endregion

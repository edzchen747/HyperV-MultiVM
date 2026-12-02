#Requires -Version 7.0
<#
.SYNOPSIS
    Interactive Terminal UI (TUI) for managing Hyper-V VMs, GPU-P, NVIDIA guest drivers, and Parsec Wi-Fi.
.DESCRIPTION
    Replaces the manual scripts (CreateMulti, DeleteMulti, StartMulti, StopMulti, ReLinkMulti, GPU-P,
    Update-NvidiaGpuDrivers, Optimize-WiFi-Parsec, Reset-WiFi-Defaults) with a unified interactive TUI
    where every command is a UI selector and edge cases are safely handled.
.EXAMPLE
    .\VM-Manager.ps1
#>
[CmdletBinding()]
param(
    [switch]$NoElevate,
    [switch]$SkipAutoWifi
)

Set-StrictMode -Version Latest

. (Join-Path $PSScriptRoot 'src\VMBackend.ps1')
. (Join-Path $PSScriptRoot 'src\TuiEngine.ps1')

# Self-elevate to Administrator for Hyper-V, VHDX mount, and Wi-Fi commands
if (-not $NoElevate -and -not (Test-IsAdministrator)) {
    $pwsh = (Get-Process -Id $PID).Path
    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$PSCommandPath`"")
    if ($SkipAutoWifi) { $argList += '-SkipAutoWifi' }
    try {
        Start-Process -FilePath $pwsh -ArgumentList $argList -Verb RunAs
        exit 0
    } catch {
        Write-Warning "Elevation cancelled or failed: $($_.Exception.Message). Continuing without Administrator privileges (read-only/limited)."
        Start-Sleep -Seconds 2
    }
}

#region Application State

$script:ActivityLog           = [System.Collections.Generic.List[string]]::new()
$script:StatusBanner          = [pscustomobject]@{ Text = 'Ready. Click any VM or Action, or press [Tab] to switch panes.'; Kind = 'Info' }
$script:SelectedIds           = [System.Collections.Generic.HashSet[guid]]::new()
$script:NewlyCreatedVmIds     = [System.Collections.Generic.HashSet[guid]]::new()
$script:VmList                = @()
$script:HostSummary           = $null
$script:Cursor                = 0
$script:Scroll                = 0
$script:ActivePane            = 'VMs'       # 'VMs' | 'Actions' | 'Log'
$script:ActionCursor          = 0
$script:ActionScrollRow       = 0
$script:HoverVmIdx            = -1
$script:HoverActionIdx        = -1
$script:AnimFrame             = 0
$script:LastLivePoll          = [DateTime]::UtcNow
$script:LogScroll             = 0

function Format-ShimmerText {
    <#
    .SYNOPSIS
        Renders text with a left-to-right per-letter luminous wave pulse (neighbouring letters smoothly fade out).
    #>
    param(
        [string]$Text,
        [int]$Width,
        [int]$Frame,
        [string]$BgAnsi = '',
        [ValidateSet('Green','Amber')][string]$Palette = 'Green'
    )
    $fit   = Format-FitText $Text $Width
    $wordL = [math]::Min($Text.Length, $Width)
    $cycle = $wordL + 5 # smooth sweep across all letters + short calm pause before next wave
    $peak  = ($Frame % $cycle) - 2

    if ($Palette -eq 'Amber') {
        $c0 = "$($script:ESC)[38;2;255;242;204m" # bright warm peak
        $c1 = "$($script:ESC)[38;2;250;186;104m" # warm amber neighbours
        $c2 = "$($script:ESC)[38;2;196;132;56m"  # outer fade
        $c3 = "$($script:ESC)[38;2;134;88;38m"   # resting amber
    } else {
        $c0 = "$($script:ESC)[38;2;218;255;226m" # luminous peak
        $c1 = "$($script:ESC)[38;2;142;234;162m" # immediate neighbours
        $c2 = "$($script:ESC)[38;2;96;178;114m"  # outer fade
        $c3 = "$($script:ESC)[38;2;66;128;80m"   # resting base green
    }

    $sb = [System.Text.StringBuilder]::new()
    for ($ci = 0; $ci -lt $fit.Length; $ci++) {
        $ch = $fit[$ci]
        if ($ci -lt $wordL) {
            $d = [math]::Abs($ci - $peak)
            $fg = switch ($d) {
                0 { $c0 }
                1 { $c1 }
                2 { $c2 }
                default { $c3 }
            }
            [void]$sb.Append($BgAnsi + $fg + $ch)
        } else {
            [void]$sb.Append($BgAnsi + $c3 + $ch)
        }
    }
    return $sb.ToString()
}
$script:LogAutoFollow         = $true
$script:LastRefresh           = Get-Date
$script:WifiNeedsResetAdapter = $null
$script:UiLayout              = $null

function Add-ActivityEntry {
    param(
        [string]$Level,
        [string]$Message
    )
    $bullet = switch ($Level) {
        'OK'    { '•' }
        'WARN'  { '▲' }
        'ERROR' { '×' }
        default { '·' }
    }
    [void]$script:ActivityLog.Add("$bullet $Message")
    if ($script:ActivityLog.Count -gt 500) {
        $script:ActivityLog.RemoveAt(0)
    }
    $script:LogAutoFollow = $true
}

function Set-StatusFromResult {
    param([pscustomobject]$Result)
    $kind = if (-not $Result.Success) { 'Error' } elseif ($Result.Warnings.Count -gt 0) { 'Warn' } else { 'Ok' }
    $lvl  = switch ($kind) { 'Error' { 'ERROR' } 'Warn' { 'WARN' } default { 'OK' } }

    $msg = $Result.Message
    if ($Result.Warnings.Count -gt 0) {
        $msg += " (Warnings: $($Result.Warnings.Count) - press [L] to view)"
    }
    $script:StatusBanner = [pscustomobject]@{ Text = $msg; Kind = $kind }
    Add-ActivityEntry -Level $lvl -Message $Result.Message
    foreach ($w in $Result.Warnings) { Add-ActivityEntry -Level 'WARN' -Message $w }
    foreach ($l in $Result.Logs)     { Add-ActivityEntry -Level 'INFO' -Message $l }
}

function Convert-ParallelEntryToOpResult {
    param([object]$Entry)
    if ($null -ne $Entry.Result -and $Entry.Result.PSObject.Properties['Success']) {
        return $Entry.Result
    }
    $errTxt = if ($Entry.Error) { $Entry.Error } else { 'Worker returned no result.' }
    return New-OpResult -Success $false -Message "$($Entry.Label) failed: $errTxt"
}

function Apply-InventoryRefreshResult {
    param(
        [object]$HostSummaryData,
        [object]$InventoryResult,
        [string]$OriginHostName = '',
        [switch]$LogSuccess
    )
    if ($null -ne $HostSummaryData) {
        $script:HostSummary = $HostSummaryData
    }
    if (-not [string]::IsNullOrWhiteSpace($OriginHostName)) {
        $script:KnownOriginGuestHostName = $OriginHostName
    }
    if ($InventoryResult -and $InventoryResult.Success) {
        $script:VmList = @($InventoryResult.Data)
        # Prune selected IDs that no longer exist
        $liveIds = [System.Collections.Generic.HashSet[guid]]::new()
        foreach ($v in $script:VmList) { [void]$liveIds.Add($v.Id) }
        $script:SelectedIds.IntersectWith($liveIds)
        if ($script:VmList.Count -eq 0) {
            $script:Cursor = 0
        } elseif ($script:Cursor -ge $script:VmList.Count) {
            $script:Cursor = $script:VmList.Count - 1
        }
        if ($LogSuccess) {
            $rCnt = @($script:VmList | Where-Object { $_.State -eq 'Running' }).Count
            $oCnt = @($script:VmList | Where-Object { $_.State -eq 'Off' }).Count
            $msg  = "Refreshed inventory: $($script:VmList.Count) VM(s) ($rCnt running, $oCnt off)."
            $script:StatusBanner = [pscustomobject]@{ Text = $msg; Kind = 'Ok' }
            Add-ActivityEntry -Level 'OK' -Message $msg
        }
    } else {
        $errMsg = if ($InventoryResult -and $InventoryResult.Message) { $InventoryResult.Message } else { 'Failed to query Hyper-V inventory.' }
        $script:VmList = @()
        $script:Cursor = 0
        $script:StatusBanner = [pscustomobject]@{ Text = $errMsg; Kind = 'Error' }
        Add-ActivityEntry -Level 'ERROR' -Message $errMsg
    }
    $script:LastRefresh = Get-Date
}

function Refresh-DashboardData {
    param(
        [switch]$ShowOverlay,
        [switch]$LogSuccess
    )
    if ($ShowOverlay) {
        Show-TuiBusyOverlay -Title 'Refreshing Hyper-V Inventory' -Message 'Querying host hardware and Hyper-V VMs in parallel...'
    }
    $newIdsArr = [guid[]]@($script:NewlyCreatedVmIds)
    $knownOrig = [string]$script:KnownOriginGuestHostName
    $tasks = @(
        @{
            Key         = 'Host'
            Label       = 'Host Hardware'
            Argument    = $null
            ScriptBlock = { param($a) Get-HostHardwareSummary }
        }
        @{
            Key         = 'Inventory'
            Label       = 'VM Inventory'
            Argument    = @{ NewIds = $newIdsArr; KnownOrigin = $knownOrig }
            ScriptBlock = {
                param($a)
                $script:KnownOriginGuestHostName = [string]$a.KnownOrigin
                $hs = [System.Collections.Generic.HashSet[guid]]::new()
                foreach ($g in @($a.NewIds)) { [void]$hs.Add([guid]$g) }
                $inv = Get-ManagedVmInventory -NewlyCreatedIds $hs
                [pscustomobject]@{ Inventory = $inv; OriginHost = $script:KnownOriginGuestHostName }
            }
        }
    )

    $results = Invoke-ParallelBackendTasks -Tasks $tasks -ThrottleLimit 2
    $hostData = $results[0].Result
    $invPack  = $results[1].Result
    $invRes   = if ($invPack -and $invPack.PSObject.Properties['Inventory']) { $invPack.Inventory } else { Convert-ParallelEntryToOpResult $results[1] }
    $origHost = if ($invPack -and $invPack.PSObject.Properties['OriginHost']) { [string]$invPack.OriginHost } else { '' }
    Apply-InventoryRefreshResult -HostSummaryData $hostData -InventoryResult $invRes -OriginHostName $origHost -LogSuccess:$LogSuccess
}

function Get-TargetVms {
    <#
    .SYNOPSIS
        Returns checked VMs if any are checked; otherwise returns the currently highlighted VM.
    #>
    if ($script:SelectedIds.Count -gt 0) {
        return @($script:VmList | Where-Object { $script:SelectedIds.Contains($_.Id) })
    }
    if ($script:VmList.Count -gt 0 -and $script:Cursor -ge 0 -and $script:Cursor -lt $script:VmList.Count) {
        return @($script:VmList[$script:Cursor])
    }
    return @()
}

#endregion

#region Action Handlers

function Invoke-PowerActionOnTargets {
    param(
        [object[]]$Targets,
        [string]$Action,
        [switch]$RequireConfirm
    )
    if ($Targets.Count -eq 0) {
        $msg = "No VM selected for '$Action'."
        $script:StatusBanner = [pscustomobject]@{ Text = $msg; Kind = 'Warn' }
        Add-ActivityEntry -Level 'WARN' -Message $msg
        return
    }

    $displayAction = if ($Action -eq 'TurnOff') { 'Force Stop' } elseif ($Action -eq 'ShutDown') { 'Shut Down' } else { $Action }

    # Short-circuit no-op force stop / shut down when all target VMs are already Off
    if ($Action -in @('TurnOff','ShutDown') -and @($Targets | Where-Object { $_.State -ne 'Off' }).Count -eq 0) {
        $msg = if ($Targets.Count -eq 1) { "'$($Targets[0].Name)' is already off." } else { "All $($Targets.Count) selected VM(s) are already off." }
        $script:StatusBanner = [pscustomobject]@{ Text = $msg; Kind = 'Info' }
        Add-ActivityEntry -Level 'INFO' -Message $msg
        return
    }

    if ($RequireConfirm) {
        $lines = @(
            "You are about to $displayAction $($Targets.Count) VM(s):"
            ''
        ) + @($Targets | ForEach-Object { "  - $($_.Name)  (Current state: $($_.State))" })
        $ok = Show-TuiConfirm -Title "Confirm $displayAction" -Lines $lines -ConfirmLabel $displayAction -Danger:($Action -eq 'TurnOff')
        if (-not $ok) {
            $msg = "$displayAction cancelled."
            $script:StatusBanner = [pscustomobject]@{ Text = $msg; Kind = 'Info' }
            Add-ActivityEntry -Level 'INFO' -Message $msg
            return
        }
    }

    $okCount = 0; $failCount = 0; $lastMsg = ''
    if ($Targets.Count -eq 1) {
        $vm = $Targets[0]
        Show-TuiBusyOverlay -Title "$displayAction VM" -Message "$displayAction '$($vm.Name)'..."
        $res = Invoke-VmPowerAction -VMId $vm.Id -Action $Action
        Set-StatusFromResult $res
        $lastMsg = $res.Message
        if ($res.Success) { $okCount++ } else { $failCount++ }
    } else {
        Show-TuiBusyOverlay -Title "$displayAction ($($Targets.Count) VMs)" -Message "Running $displayAction on $($Targets.Count) VMs in parallel (0/$($Targets.Count) done)..."
        $tasks = @($Targets | ForEach-Object {
            @{
                Key         = $_.Id.ToString()
                Label       = $_.Name
                Argument    = @{ VMId = $_.Id; Action = $Action }
                ScriptBlock = { param($a) Invoke-VmPowerAction -VMId $a.VMId -Action $a.Action }
            }
        })
        $entries = Invoke-ParallelBackendTasks -Tasks $tasks -ThrottleLimit 6 -OnTaskComplete {
            param($entry, $done, $tot)
            Show-TuiBusyOverlay -Title "$displayAction ($tot VMs)" -Message "Running in parallel ($done/$tot done — finished '$($entry.Label)')..."
        }
        foreach ($entry in $entries) {
            $res = Convert-ParallelEntryToOpResult $entry
            Set-StatusFromResult $res
            $lastMsg = $res.Message
            if ($res.Success) { $okCount++ } else { $failCount++ }
        }
    }

    if ($Targets.Count -gt 1) {
        $kind = if ($failCount -gt 0) { 'Warn' } else { 'Ok' }
        $script:StatusBanner = [pscustomobject]@{
            Text = "${displayAction}: $okCount succeeded, $failCount failed."
            Kind = $kind
        }
    } elseif ($lastMsg) {
        $script:StatusBanner.Text = $lastMsg
    }

    Refresh-DashboardData
}

function Invoke-CreateSingleVmFlow {
    $nextIdx   = Get-NextAvailableVmIndex
    $defName   = "$($script:Config.BaseName)-$nextIdx"
    $defMac    = Get-NextAvailableMac -PreferredIndex $nextIdx
    $switches  = @(Get-AvailableVmSwitches)
    $defSwitch = if ($switches -contains $script:Config.DefaultSwitch) { $script:Config.DefaultSwitch } else { $switches[0] }
    $maxCpus   = [Environment]::ProcessorCount

    $fields = @(
        @{ Name = 'Name';         Label = 'VM Name';             Type = 'text';   Value = $defName; Help = 'Unique Hyper-V VM name (auto-suggested next free index).' }
        @{ Name = 'CpuCount';     Label = 'vCPU Count';          Type = 'int';    Value = [math]::Min($script:Config.DefaultCpuCount, $maxCpus); Min = 1; Max = $maxCpus; Help = "1 to $maxCpus logical CPUs (use Left/Right or type)." }
        @{ Name = 'CpuMax';       Label = 'CPU Max Limit (%)';   Type = 'int';    Value = $script:Config.DefaultCpuMax; Min = 1; Max = 100; Step = 5; Help = 'Maximum host CPU % this VM may use (1-100).' }
        @{ Name = 'CpuReserve';   Label = 'CPU Reserve (%)';     Type = 'int';    Value = $script:Config.DefaultCpuReserve; Min = 0; Max = 100; Step = 5; Help = 'Guaranteed host CPU % reserve (must be <= CPU Max).' }
        @{ Name = 'MemoryMB';     Label = 'Startup RAM (MB)';    Type = 'int';    Value = $script:Config.DefaultMemoryMB; Min = 512; Max = 65536; Step = 512; Help = 'Auto-aligned to 2 MB multiple.' }
        @{ Name = 'DynamicMem';   Label = 'Dynamic Memory';      Type = 'toggle'; Value = $true; Help = 'Allow Hyper-V to dynamically adjust RAM between Min and Max.' }
        @{ Name = 'MemoryMaxMB';  Label = 'Max RAM (MB)';        Type = 'int';    Value = 1048576; Min = 512; Max = 1048576; Step = 1024; DisplayAliasValue = 1048576; DisplayAliasLabel = 'uncapped'; Help = 'Hyper-V default is uncapped (1048576 MB). Select to edit.' }
        @{ Name = 'SwitchName';   Label = 'Virtual Switch';      Type = 'choice'; Value = $defSwitch; Options = $switches; Help = 'Use Left/Right to choose Hyper-V Virtual Switch.' }
        @{ Name = 'MacAddress';   Label = 'Static MAC Address';  Type = 'text';   Value = $defMac; Help = 'Leave as auto-generated unique hex MAC, or enter custom unicast MAC.' }
        @{ Name = 'EnableGpuP';   Label = 'Enable GPU-P';        Type = 'toggle'; Value = $true; Help = 'Configure GPU Partitioning + 1GB/32GB MMIO space.' }
        @{ Name = 'AutoStart';    Label = 'Start After Create';  Type = 'toggle'; Value = $true; Help = 'Automatically boot the VM once creation finishes.' }
    )

    $form = Show-TuiForm -Title 'Create New Virtual Machine' -Subtitle "Differencing VHDX from $(Split-Path -Leaf $script:Config.TemplateVhdx)" -Fields $fields -SubmitLabel 'Create VM'
    if (-not $form) { return }

    Show-TuiBusyOverlay -Title 'Creating Virtual Machine' -Message "Provisioning '$($form.Name)' (syncing template if needed, disk, GPU-P)..."
    $res = New-ManagedVm `
        -Name $form.Name `
        -CpuCount $form.CpuCount `
        -CpuMax $form.CpuMax `
        -CpuReserve $form.CpuReserve `
        -MemoryStartupMB $form.MemoryMB `
        -DynamicMemory ([bool]$form.DynamicMem) `
        -MemoryMaxMB $form.MemoryMaxMB `
        -SwitchName $form.SwitchName `
        -MacAddress $form.MacAddress `
        -EnableGpuP ([bool]$form.EnableGpuP) `
        -AutoStart ([bool]$form.AutoStart)

    if ($res.Success -and $res.Data -is [guid]) {
        [void]$script:NewlyCreatedVmIds.Add($res.Data)
    }
    Set-StatusFromResult $res
    Refresh-DashboardData
}

function Invoke-CreateBatchVmFlow {
    $switches  = @(Get-AvailableVmSwitches)
    $defSwitch = if ($switches -contains $script:Config.DefaultSwitch) { $script:Config.DefaultSwitch } else { $switches[0] }
    $maxCpus   = [Environment]::ProcessorCount

    $baseName = $script:Config.BaseName
    $tplLeaf  = Split-Path -Leaf $script:Config.TemplateVhdx

    $fields = @(
        @{ Name = 'Count';       Label = 'Number of VMs';       Type = 'int';    Value = 2; Min = 1; Max = 16; Help = "Creates N new VMs using the lowest available ${baseName}-N indices." }
        @{ Name = 'CpuCount';    Label = 'vCPU Count (each)';   Type = 'int';    Value = [math]::Min($script:Config.DefaultCpuCount, $maxCpus); Min = 1; Max = $maxCpus; Help = "1 to $maxCpus logical CPUs." }
        @{ Name = 'CpuMax';      Label = 'CPU Max Limit (%)';   Type = 'int';    Value = $script:Config.DefaultCpuMax; Min = 1; Max = 100; Step = 5 }
        @{ Name = 'CpuReserve';  Label = 'CPU Reserve (%)';     Type = 'int';    Value = $script:Config.DefaultCpuReserve; Min = 0; Max = 100; Step = 5 }
        @{ Name = 'MemoryMB';    Label = 'Startup RAM (MB)';    Type = 'int';    Value = $script:Config.DefaultMemoryMB; Min = 512; Max = 65536; Step = 512 }
        @{ Name = 'DynamicMem';  Label = 'Dynamic Memory';      Type = 'toggle'; Value = $true }
        @{ Name = 'SwitchName';  Label = 'Virtual Switch';      Type = 'choice'; Value = $defSwitch; Options = $switches }
        @{ Name = 'EnableGpuP';  Label = 'Enable GPU-P';        Type = 'toggle'; Value = $true }
        @{ Name = 'AutoStart';   Label = 'Start After Create';  Type = 'toggle'; Value = $true }
    )

    $form = Show-TuiForm -Title 'Batch Create Virtual Machines' -Subtitle 'Auto-assigns free indices & unique hex MAC addresses without touching existing VMs' -Fields $fields -SubmitLabel 'Create VMs'
    if (-not $form) { return }

    # Sync/prepare Template VHDX ONCE before parallel creation so workers never race on Template copy
    Show-TuiBusyOverlay -Title 'Preparing Template VHDX' -Message "Checking $tplLeaf before batch provisioning..."
    $tplRes = Ensure-TemplateVhdxReady -AllowAutoCreateFromOrigin
    if (-not $tplRes.Success) {
        Set-StatusFromResult $tplRes
        return
    }
    Add-ActivityEntry -Level 'INFO' -Message $tplRes.Message

    # Pre-allocate all unique indices & MAC addresses up front to prevent collisions across parallel workers
    $reservedIndices = [System.Collections.Generic.HashSet[int]]::new()
    $reservedMacs    = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $plans           = [System.Collections.Generic.List[hashtable]]::new()
    for ($n = 1; $n -le $form.Count; $n++) {
        $idx  = Get-NextAvailableVmIndex -ExtraReserved $reservedIndices
        [void]$reservedIndices.Add($idx)
        $name = "$($script:Config.BaseName)-$idx"
        $mac  = Get-NextAvailableMac -PreferredIndex $idx -ExtraReserved $reservedMacs
        [void]$reservedMacs.Add($mac)
        [void]$plans.Add(@{
            Name            = $name
            CpuCount        = $form.CpuCount
            CpuMax          = $form.CpuMax
            CpuReserve      = $form.CpuReserve
            MemoryStartupMB = $form.MemoryMB
            DynamicMemory   = [bool]$form.DynamicMem
            SwitchName      = $form.SwitchName
            MacAddress      = $mac
            EnableGpuP      = [bool]$form.EnableGpuP
            AutoStart       = [bool]$form.AutoStart
        })
    }

    $okCount = 0; $failCount = 0
    if ($plans.Count -eq 1) {
        $p = $plans[0]
        Show-TuiBusyOverlay -Title 'Batch Creating (1/1)' -Message "Creating '$($p.Name)' (MAC $($p.MacAddress))..."
        $res = New-ManagedVm `
            -Name $p.Name -CpuCount $p.CpuCount -CpuMax $p.CpuMax -CpuReserve $p.CpuReserve `
            -MemoryStartupMB $p.MemoryStartupMB -DynamicMemory $p.DynamicMemory `
            -SwitchName $p.SwitchName -MacAddress $p.MacAddress `
            -EnableGpuP $p.EnableGpuP -AutoStart $p.AutoStart -SkipTemplateSync
        Set-StatusFromResult $res
        if ($res.Success) {
            if ($res.Data -is [guid]) { [void]$script:NewlyCreatedVmIds.Add($res.Data) }
            $okCount++
        } else { $failCount++ }
    } else {
        $totCount = $plans.Count
        Show-TuiBusyOverlay -Title "Batch Creating ($totCount VMs)" -Message "Provisioning $totCount VMs in parallel (0/$totCount done)..."
        $tasks = @($plans | ForEach-Object {
            @{
                Key         = $_.Name
                Label       = $_.Name
                Argument    = $_
                ScriptBlock = {
                    param($p)
                    New-ManagedVm `
                        -Name $p.Name -CpuCount $p.CpuCount -CpuMax $p.CpuMax -CpuReserve $p.CpuReserve `
                        -MemoryStartupMB $p.MemoryStartupMB -DynamicMemory $p.DynamicMemory `
                        -SwitchName $p.SwitchName -MacAddress $p.MacAddress `
                        -EnableGpuP $p.EnableGpuP -AutoStart $p.AutoStart -SkipTemplateSync
                }
            }
        })
        $entries = Invoke-ParallelBackendTasks -Tasks $tasks -ThrottleLimit 6 -OnTaskComplete {
            param($entry, $done, $tot)
            Show-TuiBusyOverlay -Title "Batch Creating ($tot VMs)" -Message "Provisioning in parallel ($done/$tot done — finished '$($entry.Label)')..."
        }
        foreach ($entry in $entries) {
            $res = Convert-ParallelEntryToOpResult $entry
            Set-StatusFromResult $res
            if ($res.Success) {
                if ($res.Data -is [guid]) { [void]$script:NewlyCreatedVmIds.Add($res.Data) }
                $okCount++
            } else { $failCount++ }
        }
    }

    $script:StatusBanner = [pscustomobject]@{
        Text = "Batch create finished: $okCount created, $failCount failed."
        Kind = if ($failCount -gt 0) { 'Warn' } else { 'Ok' }
    }
    Refresh-DashboardData
}

function Invoke-DeleteTargetsFlow {
    param([object[]]$Targets)
    if ($Targets.Count -eq 0) {
        $script:StatusBanner = [pscustomobject]@{ Text = 'No VM selected to delete.'; Kind = 'Warn' }
        return
    }

    Show-TuiBusyOverlay -Title 'Inspecting Disks' -Message "Checking attached disks and parent chains for $($Targets.Count) VM(s)..."
    $plans = [System.Collections.Generic.List[object]]::new()
    if ($Targets.Count -eq 1) {
        $pRes = Get-VmDeletionPlan -VMId $Targets[0].Id
        if ($pRes.Success) { [void]$plans.Add($pRes.Data) }
    } else {
        $planTasks = @($Targets | ForEach-Object {
            @{
                Key         = $_.Id.ToString()
                Label       = $_.Name
                Argument    = $_.Id
                ScriptBlock = { param($id) Get-VmDeletionPlan -VMId $id }
            }
        })
        $planEntries = Invoke-ParallelBackendTasks -Tasks $planTasks -ThrottleLimit 6
        foreach ($pe in $planEntries) {
            $pRes = Convert-ParallelEntryToOpResult $pe
            if ($pRes.Success) { [void]$plans.Add($pRes.Data) }
        }
    }
    if ($plans.Count -eq 0) {
        $script:StatusBanner = [pscustomobject]@{ Text = 'Selected VM(s) could not be found.'; Kind = 'Error' }
        Refresh-DashboardData
        return
    }

    # Ask whether to delete disks or keep disks
    $mode = Show-TuiSelectMenu -Title "Delete $($plans.Count) VM(s) — Choose Mode" -Subtitle 'Origin, Template, Backup, and shared VHDXs are ALWAYS protected.' -Items @(
        @{ Label = 'Delete VM + Differencing VHDX Disk(s)'; Value = 'WithDisks'; Hotkey = '1'; Color = $script:Ansi.FgRed; Description = 'Stops VM, removes from Hyper-V, deletes its differencing VHDX.' }
        @{ Label = 'Remove VM Registration Only (Keep Disks)'; Value = 'KeepDisks'; Hotkey = '2'; Color = $script:Ansi.FgYellow; Description = 'Stops VM and unregisters it; VHDX files stay intact for Relink.' }
    )
    if (-not $mode) { return }
    $deleteDisks = ($mode -eq 'WithDisks')

    $confirmLines = [System.Collections.Generic.List[string]]::new()
    [void]$confirmLines.Add("Mode: $(if ($deleteDisks) { 'DELETE VM AND DIFFERENCING DISKS (PERMANENT)' } else { 'Remove VM registration only (keep VHDX files)' })")
    [void]$confirmLines.Add('')
    foreach ($p in $plans) {
        [void]$confirmLines.Add("VM: $($p.VMName)  [State: $($p.State)]")
        if ($deleteDisks) {
            foreach ($d in $p.DeletableDisks) { [void]$confirmLines.Add("   [DELETE]    $d") }
        }
        foreach ($pr in $p.ProtectedDisks) {
            [void]$confirmLines.Add("   [PROTECTED] $($pr.Path) ($($pr.Reason))")
        }
    }

    $ok = Show-TuiConfirm -Title "CONFIRM DELETION ($($plans.Count) VM)" -Lines $confirmLines.ToArray() -ConfirmLabel 'Delete Permanently' -Danger
    if (-not $ok) { return }

    $okCount = 0; $failCount = 0
    if ($plans.Count -eq 1) {
        $p = $plans[0]
        Show-TuiBusyOverlay -Title 'Deleting Virtual Machine' -Message "Stopping & removing '$($p.VMName)'..."
        $res = Remove-ManagedVm -VMId $p.VMId -DeleteDisks $deleteDisks
        Set-StatusFromResult $res
        if ($res.Success) {
            $okCount++
            [void]$script:SelectedIds.Remove($p.VMId)
        } else {
            $failCount++
        }
    } else {
        $totDel = $plans.Count
        Show-TuiBusyOverlay -Title "Deleting $totDel VMs" -Message "Stopping & removing $totDel VMs in parallel (0/$totDel done)..."
        $delTasks = @($plans | ForEach-Object {
            @{
                Key         = $_.VMId.ToString()
                Label       = $_.VMName
                Argument    = @{ VMId = $_.VMId; DeleteDisks = $deleteDisks }
                ScriptBlock = { param($a) Remove-ManagedVm -VMId $a.VMId -DeleteDisks $a.DeleteDisks }
            }
        })
        $delEntries = Invoke-ParallelBackendTasks -Tasks $delTasks -ThrottleLimit 6 -OnTaskComplete {
            param($entry, $done, $tot)
            Show-TuiBusyOverlay -Title "Deleting $tot VMs" -Message "Removing in parallel ($done/$tot done — finished '$($entry.Label)')..."
        }
        for ($di = 0; $di -lt $delEntries.Count; $di++) {
            $res = Convert-ParallelEntryToOpResult $delEntries[$di]
            Set-StatusFromResult $res
            if ($res.Success) {
                $okCount++
                [void]$script:SelectedIds.Remove($plans[$di].VMId)
            } else {
                $failCount++
            }
        }
    }

    if ($plans.Count -gt 1) {
        $script:StatusBanner = [pscustomobject]@{
            Text = "Delete finished: $okCount deleted, $failCount failed."
            Kind = if ($failCount -gt 0) { 'Warn' } else { 'Ok' }
        }
    }
    Refresh-DashboardData
}

function Invoke-InspectVmFlow {
    param([object]$Vm)
    if (-not $Vm) { return }

    $lines = [System.Collections.Generic.List[string]]::new()
    [void]$lines.Add("=== VM Overview: $($Vm.Name) ===")
    [void]$lines.Add("GUID             : $($Vm.Id)")
    [void]$lines.Add("State / Status   : $($Vm.State) ($($Vm.Status))")
    $expHost = Get-ExpectedGuestHostName -MacAddress $Vm.MacAddress -IsManaged ([bool]$Vm.IsManaged)
    $gHostTx = if ($Vm.GuestHostName) { $Vm.GuestHostName } else { '(not reported yet)' }
    $setupTx = if ($Vm.IsSettingUp) { 'First-boot setup in progress' } elseif ($Vm.KvpSetupState) { $Vm.KvpSetupState } elseif ($Vm.State -eq 'Running') { 'Ready' } else { '-' }
    [void]$lines.Add("Guest Hostname   : $gHostTx$(if ($expHost) { "  (expected: $expHost)" } else { '' })")
    [void]$lines.Add("Setup Status     : $setupTx")
    if ($Vm.PSObject.Properties['WaitingForParsec'] -and $Vm.WaitingForParsec -and $Vm.PSObject.Properties['ParsecWaitingInfo'] -and $Vm.ParsecWaitingInfo) {
        $pw = $Vm.ParsecWaitingInfo
        $tsNote = if ($pw.Timestamp) { ", since $($pw.Timestamp)" } else { '' }
        [void]$lines.Add("Parsec Status    : ⚠ Waiting for Parsec email approval ($($pw.File)$tsNote)")
    } elseif ($Vm.PSObject.Properties['WaitingForParsec'] -and $Vm.WaitingForParsec) {
        [void]$lines.Add('Parsec Status    : ⚠ Waiting for Parsec email approval')
    } elseif ($Vm.State -eq 'Running') {
        [void]$lines.Add('Parsec Status    : Ready (no .waiting file)')
    }
    [void]$lines.Add("Generation       : Gen $($Vm.Generation)")
    [void]$lines.Add("Duplicate Name?  : $(if ($Vm.DuplicateName) { 'YES - Warning: another VM shares this name!' } else { 'No' })")
    [void]$lines.Add("Uptime           : $($Vm.Uptime)")
    [void]$lines.Add("Config Path      : $($Vm.Path)")
    [void]$lines.Add("Checkpoints      : $($Vm.CheckpointType)")
    [void]$lines.Add('')
    [void]$lines.Add('=== Compute & GPU ===')
    [void]$lines.Add("vCPUs            : $($Vm.CpuCount)  (Reserve: $($Vm.CpuReserve)%, Max: $($Vm.CpuMax)%, Live Usage: $($Vm.CpuUsage)%)")
    [void]$lines.Add("Memory           : Startup $($Vm.MemoryStartupMB) MB | Assigned $($Vm.MemoryAssignedMB) MB | Dynamic: $($Vm.DynamicMemoryEnabled)")
    [void]$lines.Add("GPU-P Enabled    : $(if ($Vm.HasGpuP) { 'Yes' } else { 'No' })")
    [void]$lines.Add('')
    [void]$lines.Add('=== Network ===')
    [void]$lines.Add("Virtual Switch   : $($Vm.SwitchName)")
    [void]$lines.Add("MAC Address      : $($Vm.MacAddress)")
    [void]$lines.Add("IPv4 Address     : $($Vm.IpAddress)")
    [void]$lines.Add('')
    [void]$lines.Add("=== Storage (Health: $($Vm.DiskHealth)) ===")
    if ($Vm.Disks.Count -eq 0) {
        [void]$lines.Add('  (No virtual hard disks attached)')
    } else {
        $fmtBytes = {
            param([int64]$Bytes)
            if ($Bytes -lt 0)      { return 'N/A' }
            if ($Bytes -ge 1GB)    { return ('{0:N2} GB' -f ($Bytes / 1GB)) }
            if ($Bytes -ge 1MB)    { return ('{0:N1} MB' -f ($Bytes / 1MB)) }
            if ($Bytes -ge 1KB)    { return ('{0:N1} KB' -f ($Bytes / 1KB)) }
            return "$Bytes B"
        }
        foreach ($d in $Vm.Disks) {
            $diskBytes = if ($d.PSObject.Properties['FileSizeBytes']) { [int64]$d.FileSizeBytes } else { [int64]-1 }
            if ($d.Path -and (Test-Path -LiteralPath $d.Path)) {
                try { $diskBytes = [int64](Get-Item -LiteralPath $d.Path -ErrorAction Stop).Length } catch { }
            }
            $sizeTx = & $fmtBytes $diskBytes
            [void]$lines.Add("  Disk   : $($d.Path)")
            [void]$lines.Add("  Size   : $sizeTx")
            [void]$lines.Add("  Status : Exists=$($d.Exists) | Type=$($d.VhdType)")
            if ($d.ParentPath) {
                $pBytes = if ($d.PSObject.Properties['ParentSizeBytes']) { [int64]$d.ParentSizeBytes } else { [int64]-1 }
                if ($d.ParentExists -and (Test-Path -LiteralPath $d.ParentPath)) {
                    try { $pBytes = [int64](Get-Item -LiteralPath $d.ParentPath -ErrorAction Stop).Length } catch { }
                }
                $pSizeNote = if ($pBytes -ge 0) { ", $(& $fmtBytes $pBytes)" } else { '' }
                [void]$lines.Add("  Parent : $($d.ParentPath) (Exists=$($d.ParentExists)$pSizeNote)")
            }
            [void]$lines.Add('')
        }
    }

    Show-TuiTextViewer -Title "Inspect VM — $($Vm.Name)" -Lines $lines.ToArray()
}

function Invoke-RelinkOrphansFlow {
    Show-TuiBusyOverlay -Title 'Scanning Orphaned Disks' -Message "Inspecting $($script:Config.DisksDir)..."
    $orphRes = Get-OrphanedVhdxDisks
    if (-not $orphRes.Success) {
        Set-StatusFromResult $orphRes
        return
    }
    $orphans = @($orphRes.Data)
    if ($orphans.Count -eq 0) {
        $disksLeaf = Split-Path -Leaf $script:Config.DisksDir
        $msg = "No orphaned .vhdx files found in $disksLeaf."
        $script:StatusBanner = [pscustomobject]@{ Text = $msg; Kind = 'Info' }
        Add-ActivityEntry -Level 'INFO' -Message $msg
        return
    }

    $items = @($orphans | ForEach-Object {
        $pStatus = if ($_.ParentPath) {
            if ($_.ParentExists) { "Parent OK" } else { "MISSING PARENT!" }
        } else { 'Standalone' }
        @{
            Label       = $_.FileName
            Value       = $_
            Description = "$($_.SizeGB) GB | $($_.VhdType) | $pStatus"
            Checked     = $_.ParentExists
        }
    })

    $chosen = Show-TuiMultiSelect -Title 'Relink Orphaned VHDX Disks' -Subtitle 'Select VHDX files to re-register as Hyper-V VMs' -Items $items
    if ($null -eq $chosen -or $chosen.Count -eq 0) { return }

    # Pre-allocate unique MACs for all selected disks up front so parallel workers never collide
    $reservedMacs = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $relinkPlans  = [System.Collections.Generic.List[hashtable]]::new()
    foreach ($disk in $chosen) {
        $prefIdx = 1
        if ($disk.Name -match '-(\d+)$') {
            $parsedPref = 0
            if ([int]::TryParse($matches[1], [ref]$parsedPref) -and $parsedPref -gt 0) { $prefIdx = $parsedPref }
        }
        $mac = Get-NextAvailableMac -PreferredIndex $prefIdx -ExtraReserved $reservedMacs
        [void]$reservedMacs.Add($mac)
        [void]$relinkPlans.Add(@{ Path = $disk.Path; Name = $disk.Name; FileName = $disk.FileName; Mac = $mac })
    }

    $okCount = 0; $failCount = 0
    if ($relinkPlans.Count -eq 1) {
        $rp = $relinkPlans[0]
        Show-TuiBusyOverlay -Title 'Relinking Disk' -Message "Registering '$($rp.Name)' from $($rp.FileName)..."
        $res = Invoke-RelinkVhdx -VhdxPath $rp.Path -VmName $rp.Name -MacAddress $rp.Mac
        Set-StatusFromResult $res
        if ($res.Success) { $okCount++ } else { $failCount++ }
    } else {
        $totRel = $relinkPlans.Count
        Show-TuiBusyOverlay -Title "Relinking $totRel Disks" -Message "Registering $totRel VMs in parallel (0/$totRel done)..."
        $relTasks = @($relinkPlans | ForEach-Object {
            @{
                Key         = $_.Name
                Label       = $_.Name
                Argument    = $_
                ScriptBlock = { param($a) Invoke-RelinkVhdx -VhdxPath $a.Path -VmName $a.Name -MacAddress $a.Mac }
            }
        })
        $relEntries = Invoke-ParallelBackendTasks -Tasks $relTasks -ThrottleLimit 6 -OnTaskComplete {
            param($entry, $done, $tot)
            Show-TuiBusyOverlay -Title "Relinking $tot Disks" -Message "Registering in parallel ($done/$tot done — finished '$($entry.Label)')..."
        }
        foreach ($entry in $relEntries) {
            $res = Convert-ParallelEntryToOpResult $entry
            Set-StatusFromResult $res
            if ($res.Success) { $okCount++ } else { $failCount++ }
        }
    }

    $script:StatusBanner = [pscustomobject]@{
        Text = "Relink finished: $okCount relinked, $failCount failed."
        Kind = if ($failCount -gt 0) { 'Warn' } else { 'Ok' }
    }
    Refresh-DashboardData
}

function Invoke-GpuPFlow {
    param([object[]]$Targets)
    if ($Targets.Count -eq 0) {
        $msg = 'No VM selected for GPU-P.'
        $script:StatusBanner = [pscustomobject]@{ Text = $msg; Kind = 'Warn' }
        Add-ActivityEntry -Level 'WARN' -Message $msg
        return
    }

    $choice = Show-TuiSelectMenu -Title "Configure GPU-P ($($Targets.Count) VM selected)" -Subtitle 'VMs must be Off to modify GPU Partitioning.' -Items @(
        @{ Label = 'Enable / Re-apply GPU-P Passthrough'; Value = 'Enable';  Hotkey = 'E'; Color = $script:Ansi.FgGreen }
        @{ Label = 'Remove GPU-P Adapter';                Value = 'Disable'; Hotkey = 'R'; Color = $script:Ansi.FgYellow }
    )
    if (-not $choice) { return }

    $enable = ($choice -eq 'Enable')
    $okCount = 0; $failCount = 0
    if ($Targets.Count -eq 1) {
        $vm = $Targets[0]
        Show-TuiBusyOverlay -Title 'Configuring GPU-P' -Message "$choice GPU-P on '$($vm.Name)'..."
        $res = Set-VmGpuPassthrough -VMId $vm.Id -Enable $enable
        Set-StatusFromResult $res
        if ($res.Success) { $okCount++ } else { $failCount++ }
    } else {
        $totGpu = $Targets.Count
        Show-TuiBusyOverlay -Title "Configuring GPU-P ($totGpu VMs)" -Message "Applying GPU-P ($choice) on $totGpu VMs in parallel (0/$totGpu done)..."
        $gpuTasks = @($Targets | ForEach-Object {
            @{
                Key         = $_.Id.ToString()
                Label       = $_.Name
                Argument    = @{ VMId = $_.Id; Enable = $enable }
                ScriptBlock = { param($a) Set-VmGpuPassthrough -VMId $a.VMId -Enable $a.Enable }
            }
        })
        $gpuEntries = Invoke-ParallelBackendTasks -Tasks $gpuTasks -ThrottleLimit 6 -OnTaskComplete {
            param($entry, $done, $tot)
            Show-TuiBusyOverlay -Title "Configuring GPU-P ($tot VMs)" -Message "Running in parallel ($done/$tot done — finished '$($entry.Label)')..."
        }
        foreach ($entry in $gpuEntries) {
            $res = Convert-ParallelEntryToOpResult $entry
            Set-StatusFromResult $res
            if ($res.Success) { $okCount++ } else { $failCount++ }
        }
    }
    if ($Targets.Count -gt 1) {
        $script:StatusBanner = [pscustomobject]@{
            Text = "GPU-P ${choice}: $okCount succeeded, $failCount failed."
            Kind = if ($failCount -gt 0) { 'Warn' } else { 'Ok' }
        }
    }
    Refresh-DashboardData
}

function Invoke-RefreshTemplateFlow {
    $origLeaf = Split-Path -Leaf $script:Config.OriginVhdx
    $tplLeaf  = Split-Path -Leaf $script:Config.TemplateVhdx
    Show-TuiBusyOverlay -Title 'Inspecting Template & VMs' -Message "Checking Origin state and snapshotting VMs that depend on $tplLeaf..."
    $planRes = Get-TemplateRebuildPlan
    if (-not $planRes.Success) {
        Set-StatusFromResult $planRes
        return
    }
    $specs = @($planRes.Data.DependentVms)

    $lines = [System.Collections.Generic.List[string]]::new()
    if ($specs.Count -gt 0) {
        [void]$lines.Add("This will perform a full rebuild from ${origLeaf}:")
        [void]$lines.Add("  1. Delete all $($specs.Count) dependent VM(s) and their differencing VHDX disks")
        [void]$lines.Add("  2. Copy $origLeaf -> $tplLeaf")
        [void]$lines.Add("  3. Recreate all $($specs.Count) VM(s) in parallel with identical settings & MACs")
        [void]$lines.Add('')
        foreach ($s in $specs) {
            $runNote = if ($s.WasRunning) { 'Running -> will auto-start' } else { "$($s.State) -> stays off" }
            $macNote = if ($s.MacAddress) { $s.MacAddress } else { 'auto MAC' }
            [void]$lines.Add("  [DELETE] $($s.Name) ($runNote · $($s.CpuCount)vCPU · $($s.MemoryStartupMB)MB · $macNote)")
        }
        [void]$lines.Add('')
        [void]$lines.Add('WARNING: All data inside the listed VMs differencing disks will be permanently wiped.')
    } else {
        [void]$lines.Add("No VMs currently depend on $tplLeaf.")
        [void]$lines.Add("This will copy $origLeaf -> $tplLeaf.")
        [void]$lines.Add('')
        [void]$lines.Add('Note: Copying a large VHDX may take 15-60 seconds depending on SSD speed.')
    }

    $confirmTitle = if ($specs.Count -gt 0) { "Refresh Template & Rebuild $($specs.Count) VM(s)" } else { 'Refresh Template from Origin VHDX' }
    $confirmBtn   = if ($specs.Count -gt 0) { 'Delete, Refresh & Rebuild' } else { 'Refresh Template' }
    if (-not (Show-TuiConfirm -Title $confirmTitle -Lines $lines.ToArray() -ConfirmLabel $confirmBtn -Danger:($specs.Count -gt 0))) { return }

    # Stage 1: Delete all dependent VMs + differencing disks in parallel
    if ($specs.Count -gt 0) {
        $delFail = 0
        if ($specs.Count -eq 1) {
            $s0 = $specs[0]
            Show-TuiBusyOverlay -Title 'Stage 1/3: Deleting VM' -Message "Stopping & removing '$($s0.Name)'..."
            $dRes = Remove-ManagedVm -VMId $s0.VMId -DeleteDisks $true
            Set-StatusFromResult $dRes
            if ($dRes.Success) { [void]$script:SelectedIds.Remove($s0.VMId) } else { $delFail++ }
        } else {
            $tot = $specs.Count
            Show-TuiBusyOverlay -Title "Stage 1/3: Deleting $tot VMs" -Message "Stopping & removing $tot VMs in parallel (0/$tot done)..."
            $delTasks = @($specs | ForEach-Object {
                @{
                    Key         = $_.VMId.ToString()
                    Label       = $_.Name
                    Argument    = $_.VMId
                    ScriptBlock = { param($id) Remove-ManagedVm -VMId $id -DeleteDisks $true }
                }
            })
            $delEntries = Invoke-ParallelBackendTasks -Tasks $delTasks -ThrottleLimit 6 -OnTaskComplete {
                param($entry, $done, $t)
                Show-TuiBusyOverlay -Title "Stage 1/3: Deleting $t VMs" -Message "Removing in parallel ($done/$t done — finished '$($entry.Label)')..."
            }
            for ($i = 0; $i -lt $delEntries.Count; $i++) {
                $dRes = Convert-ParallelEntryToOpResult $delEntries[$i]
                Set-StatusFromResult $dRes
                if ($dRes.Success) { [void]$script:SelectedIds.Remove($specs[$i].VMId) } else { $delFail++ }
            }
        }
        if ($delFail -gt 0) {
            $msg = "Aborted template refresh: $delFail VM(s) failed to delete."
            $script:StatusBanner = [pscustomobject]@{ Text = $msg; Kind = 'Error' }
            Add-ActivityEntry -Level 'ERROR' -Message $msg
            Refresh-DashboardData
            return
        }
    }

    # Stage 2: Refresh Template from Origin
    $stageLabel = if ($specs.Count -gt 0) { 'Stage 2/3: Refreshing Template VHDX' } else { 'Refreshing Template VHDX' }
    Show-TuiBusyOverlay -Title $stageLabel -Message "Copying $origLeaf -> $tplLeaf (please wait)..."
    $refRes = Invoke-RefreshTemplateVhdx
    Set-StatusFromResult $refRes
    if (-not $refRes.Success) {
        Refresh-DashboardData
        return
    }

    # Stage 3: Recreate all snapshotted VMs in parallel from the fresh Template
    if ($specs.Count -gt 0) {
        # Ensure any VM without a static MAC gets a unique pre-allocated MAC before parallel launch
        $reservedMacs = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
        foreach ($s in $specs) {
            if (-not [string]::IsNullOrWhiteSpace($s.MacAddress)) { [void]$reservedMacs.Add($s.MacAddress) }
        }
        foreach ($s in $specs) {
            if ([string]::IsNullOrWhiteSpace($s.MacAddress)) {
                $pIdx = 1
                if ($s.Name -match '-(\d+)$') {
                    $parsed = 0
                    if ([int]::TryParse($matches[1], [ref]$parsed) -and $parsed -gt 0) { $pIdx = $parsed }
                }
                $allocMac = Get-NextAvailableMac -PreferredIndex $pIdx -ExtraReserved $reservedMacs
                [void]$reservedMacs.Add($allocMac)
                $s.MacAddress = $allocMac
            }
        }

        $okCount = 0; $failCount = 0
        if ($specs.Count -eq 1) {
            $s0 = $specs[0]
            Show-TuiBusyOverlay -Title 'Stage 3/3: Recreating VM' -Message "Provisioning '$($s0.Name)' from refreshed template..."
            $cRes = New-ManagedVm `
                -Name $s0.Name -CpuCount $s0.CpuCount -CpuMax $s0.CpuMax -CpuReserve $s0.CpuReserve `
                -MemoryStartupMB $s0.MemoryStartupMB -DynamicMemory $s0.DynamicMemory `
                -MemoryMinMB $s0.MemoryMinMB -MemoryMaxMB $s0.MemoryMaxMB `
                -SwitchName $s0.SwitchName -MacAddress $s0.MacAddress `
                -EnableGpuP $s0.EnableGpuP -AutoStart $s0.WasRunning -SkipTemplateSync
            Set-StatusFromResult $cRes
            if ($cRes.Success) {
                if ($cRes.Data -is [guid]) { [void]$script:NewlyCreatedVmIds.Add($cRes.Data) }
                $okCount++
            } else { $failCount++ }
        } else {
            $tot = $specs.Count
            Show-TuiBusyOverlay -Title "Stage 3/3: Recreating $tot VMs" -Message "Provisioning $tot VMs in parallel (0/$tot done)..."
            $createTasks = @($specs | ForEach-Object {
                @{
                    Key         = $_.Name
                    Label       = $_.Name
                    Argument    = $_
                    ScriptBlock = {
                        param($s)
                        New-ManagedVm `
                            -Name $s.Name -CpuCount $s.CpuCount -CpuMax $s.CpuMax -CpuReserve $s.CpuReserve `
                            -MemoryStartupMB $s.MemoryStartupMB -DynamicMemory $s.DynamicMemory `
                            -MemoryMinMB $s.MemoryMinMB -MemoryMaxMB $s.MemoryMaxMB `
                            -SwitchName $s.SwitchName -MacAddress $s.MacAddress `
                            -EnableGpuP $s.EnableGpuP -AutoStart $s.WasRunning -SkipTemplateSync
                    }
                }
            })
            $createEntries = Invoke-ParallelBackendTasks -Tasks $createTasks -ThrottleLimit 6 -OnTaskComplete {
                param($entry, $done, $t)
                Show-TuiBusyOverlay -Title "Stage 3/3: Recreating $t VMs" -Message "Provisioning in parallel ($done/$t done — finished '$($entry.Label)')..."
            }
            foreach ($entry in $createEntries) {
                $cRes = Convert-ParallelEntryToOpResult $entry
                Set-StatusFromResult $cRes
                if ($cRes.Success) {
                    if ($cRes.Data -is [guid]) { [void]$script:NewlyCreatedVmIds.Add($cRes.Data) }
                    $okCount++
                } else { $failCount++ }
            }
        }

        $summaryMsg = "Template refreshed & rebuilt $okCount/$($specs.Count) VM(s)$(if ($failCount -gt 0) { " ($failCount failed)" } else { '' })."
        $script:StatusBanner = [pscustomobject]@{
            Text = $summaryMsg
            Kind = if ($failCount -gt 0) { 'Warn' } else { 'Ok' }
        }
        Add-ActivityEntry -Level $(if ($failCount -gt 0) { 'WARN' } else { 'OK' }) -Message $summaryMsg
    }

    Refresh-DashboardData
}

function Invoke-StageNvidiaDriverFlow {
    Show-TuiBusyOverlay -Title 'Detecting Host NVIDIA Driver' -Message 'Scanning Windows DriverStore...'
    $drvInfo = Get-HostNvidiaDriverInfo
    if (-not $drvInfo.Success) {
        Set-StatusFromResult $drvInfo
        return
    }
    $drv = $drvInfo.Data

    # Build VHDX picker: Origin first, then individual Off VMs' disks
    $vhdxOptions = [System.Collections.Generic.List[hashtable]]::new()
    if (Test-Path -LiteralPath $script:Config.OriginVhdx) {
        $origLeaf = Split-Path -Leaf $script:Config.OriginVhdx
        [void]$vhdxOptions.Add(@{
            Label       = "$origLeaf (Recommended Master)"
            Value       = $script:Config.OriginVhdx
            Hotkey      = '1'
            Color       = $script:Ansi.FgGreen
            Description = 'Base image for future templates; safe while current VMs run.'
        })
    }
    foreach ($vm in $script:VmList) {
        foreach ($d in $vm.Disks) {
            if ($d.Exists) {
                [void]$vhdxOptions.Add(@{
                    Label       = "$($vm.Name) — $(Split-Path -Leaf $d.Path)"
                    Value       = $d.Path
                    Disabled    = ($vm.State -ne 'Off')
                    Description = if ($vm.State -ne 'Off') { "VM is $($vm.State) — must be Off to stage driver" } else { "VM is Off — ready to stage" }
                })
            }
        }
    }

    if ($vhdxOptions.Count -eq 0) {
        $script:StatusBanner = [pscustomobject]@{ Text = 'No eligible VHDX files found.'; Kind = 'Warn' }
        return
    }

    $targetVhdx = Show-TuiSelectMenu -Title "Stage NVIDIA Driver v$($drv.Version) ($($drv.Package))" -Subtitle 'Select target VHDX to stage HostDriverStore package into' -Items $vhdxOptions.ToArray()
    if (-not $targetVhdx) { return }

    $runMode = Show-TuiSelectMenu -Title "Stage into $(Split-Path -Leaf $targetVhdx)" -Subtitle 'Choose Dry Run (preview) or Mount & Copy' -Items @(
        @{ Label = 'Dry Run (Validate Only)'; Value = 'DryRun'; Hotkey = 'D'; Color = $script:Ansi.FgCyan;  Description = 'Checks driver, parent chains, and locks without mounting.' }
        @{ Label = 'Mount VHDX & Stage Driver'; Value = 'Apply'; Hotkey = 'A'; Color = $script:Ansi.FgGreen; Description = 'Mounts VHDX, copies driver to HostDriverStore, dismounts cleanly.' }
    )
    if (-not $runMode) { return }

    Show-TuiBusyOverlay -Title 'Staging NVIDIA GPU Driver' -Message "Processing $(Split-Path -Leaf $targetVhdx)..."
    $res = Invoke-StageNvidiaDriver -VhdxPath $targetVhdx -DryRun:($runMode -eq 'DryRun')
    Set-StatusFromResult $res

    # Show detailed result (includes guest pnputil install command!)
    $outLines = @("Result: $($res.Message)", '') + @($res.Logs)
    Show-TuiTextViewer -Title 'NVIDIA Driver Staging Output' -Lines $outLines -AccentColor $(if ($res.Success) { $script:Ansi.FgGreen } else { $script:Ansi.FgRed })
}

function Invoke-WifiStatusFlow {
    $adapters = @(Get-HostNetworkAdapters)
    if ($adapters.Count -eq 0) {
        $script:StatusBanner = [pscustomobject]@{ Text = 'No active network adapters found.'; Kind = 'Error' }
        return
    }
    $items = @($adapters | ForEach-Object {
        @{
            Label       = $_.Name
            Value       = $_.Name
            Description = "$($_.Description)  [$($_.Status) | $($_.LinkSpeed)]"
        }
    })
    $chosen = Show-TuiSelectMenu -Title 'Inspect Wi-Fi / Parsec Status — Select Adapter' -Subtitle 'Read-only inspection (does not restart adapter)' -Items $items
    if (-not $chosen) { return }

    $res = Get-WifiParsecStatus -AdapterName $chosen
    if (-not $res.Success) {
        Set-StatusFromResult $res
        return
    }
    Show-TuiTextViewer -Title "Wi-Fi & Parsec Status — $chosen" -Lines @($res.Data)
}

function Invoke-WifiParsecFlow {
    param([ValidateSet('Optimize','Reset')][string]$Mode)

    Show-TuiBusyOverlay -Title 'Scanning Network Adapters' -Message 'Querying host adapters...'
    $adapters = @(Get-HostNetworkAdapters)
    if ($adapters.Count -eq 0) {
        $script:StatusBanner = [pscustomobject]@{ Text = 'No active network adapters found.'; Kind = 'Error' }
        return
    }

    $items = @($adapters | ForEach-Object {
        @{
            Label       = $_.Name
            Value       = $_.Name
            Description = "$($_.Description)  [$($_.Status) | $($_.LinkSpeed)]"
        }
    })
    $chosenAdapter = Show-TuiSelectMenu -Title "Wi-Fi Parsec ($Mode) — Select Adapter" -Subtitle 'Adapter will briefly disconnect (~3-5s) when restarted' -Items $items
    if (-not $chosenAdapter) { return }

    $disableBgScan = $false
    if ($Mode -eq 'Optimize') {
        $bgChoice = Show-TuiSelectMenu -Title "Optimize '$chosenAdapter' for Parsec" -Subtitle 'Choose whether to also disable WLAN AutoConfig background scanning' -Items @(
            @{ Label = 'Standard Parsec Optimization';              Value = 'Standard'; Hotkey = '1'; Color = $script:Ansi.FgGreen;  Description = 'SMPS off, RSC/Coalescing off, URO off, Max Power (instant effect).' }
            @{ Label = 'Optimization + Disable Background Scan';    Value = 'NoBgScan'; Hotkey = '2'; Color = $script:Ansi.FgYellow; Description = 'Also disables periodic WLAN scanning (stops micro-stutters; hides new SSIDs).' }
        )
        if (-not $bgChoice) { return }
        $disableBgScan = ($bgChoice -eq 'NoBgScan')
    }

    $confirmLines = @(
        "Adapter : $chosenAdapter"
        "Action  : $Mode instant Parsec Wi-Fi & UDP settings"
        $(if ($Mode -eq 'Optimize') { "Disable WLAN Background Scan: $disableBgScan" } else { "Restores default adapter properties, power saving, URO, and AutoConfig." })
        ''
        "Warning: '$chosenAdapter' will restart and briefly disconnect (~3-5 seconds)."
    )
    if (-not (Show-TuiConfirm -Title "Confirm Wi-Fi $Mode" -Lines $confirmLines -ConfirmLabel "Apply $Mode")) { return }

    Show-TuiBusyOverlay -Title "Wi-Fi $Mode" -Message "Applying settings and restarting '$chosenAdapter'..."
    $res = Invoke-WifiParsecProfile -Mode $Mode -AdapterName $chosenAdapter -DisableBackgroundScan $disableBgScan
    Set-StatusFromResult $res
    if ($res.Success) {
        if ($Mode -eq 'Optimize') { $script:WifiNeedsResetAdapter = $chosenAdapter }
        elseif ($Mode -eq 'Reset' -and $script:WifiNeedsResetAdapter -ieq $chosenAdapter) { $script:WifiNeedsResetAdapter = $null }
    }

    $outLines = @("Result: $($res.Message)", '') + @($res.Logs)
    if ($res.Warnings.Count -gt 0) {
        $outLines += @('', '=== Warnings ===') + @($res.Warnings | ForEach-Object { "[WARN] $_" })
    }
    Show-TuiTextViewer -Title "Wi-Fi $Mode Output" -Lines $outLines -AccentColor $(if ($res.Success) { $script:Ansi.FgGreen } else { $script:Ansi.FgRed })
}

function Test-IsOriginVm {
    <#
    .SYNOPSIS
        Returns $true if the VM appears to be an Origin / Master / Template VM (by name or directly attached Origin/Template VHDX).
    #>
    param([object]$Vm)
    if (-not $Vm) { return $false }
    if ($Vm.Name -match '(?i)(Origin|Template|Master)') { return $true }
    if ($Vm.Disks) {
        foreach ($d in $Vm.Disks) {
            if ($d.Path) {
                $leaf = Split-Path -Leaf $d.Path
                if ($leaf -match '(?i)(Origin|Template)') { return $true }
            }
        }
    }
    return $false
}

function Invoke-GenericStartFlow {
    if ($script:VmList.Count -eq 0) {
        $msg = 'No Hyper-V VMs found to start.'
        $script:StatusBanner = [pscustomobject]@{ Text = $msg; Kind = 'Info' }
        Add-ActivityEntry -Level 'INFO' -Message $msg
        return
    }
    $nonOrigin    = @($script:VmList | Where-Object { -not (Test-IsOriginVm $_) })
    $managed      = @($script:VmList | Where-Object { $_.IsManaged -and -not (Test-IsOriginVm $_) })
    $startable    = @($script:VmList | Where-Object { $_.State -ne 'Running' })
    $nonOriginOff = @($nonOrigin | Where-Object { $_.State -ne 'Running' })
    if ($startable.Count -eq 0) {
        $msg = "All $($script:VmList.Count) VM(s) are already running."
        $script:StatusBanner = [pscustomobject]@{ Text = $msg; Kind = 'Info' }
        Add-ActivityEntry -Level 'INFO' -Message $msg
        return
    }

    $choice = Show-TuiSelectMenu -Title 'Start VMs' -Subtitle 'Origin / Template VMs excluded by default' -Items @(
        @{ Label = "All VMs except Origin ($($nonOriginOff.Count) off / $($nonOrigin.Count) total)"; Value = 'AllNonOrigin'; Hotkey = '1'; Disabled = ($nonOrigin.Count -eq 0); Color = $script:Ansi.FgGreen }
        @{ Label = "All Managed $($script:Config.BaseName)-* VMs ($($managed.Count))";             Value = 'Managed';      Hotkey = '2'; Disabled = ($managed.Count -eq 0);   Color = $script:Ansi.FgGreen }
        @{ Label = "Pick Specific VMs... ($($startable.Count) not running)";                        Value = 'Pick';         Hotkey = '3'; Color = $script:Ansi.FgCyan }
        @{ Label = "All VMs including Origin ($($script:VmList.Count) total)";                      Value = 'All';          Hotkey = '4'; Color = $script:Ansi.FgYellow }
    )
    if (-not $choice) { return }

    switch ($choice) {
        'AllNonOrigin' { Invoke-PowerActionOnTargets -Targets $nonOrigin -Action 'Start' }
        'Managed'      { Invoke-PowerActionOnTargets -Targets $managed -Action 'Start' }
        'All'          { Invoke-PowerActionOnTargets -Targets @($script:VmList) -Action 'Start' -RequireConfirm }
        'Pick' {
            $items = @($script:VmList | ForEach-Object {
                $tag = if (Test-IsOriginVm $_) { ' [ORIGIN]' } else { '' }
                @{
                    Label       = "$($_.Name)$tag"
                    Value       = $_
                    Description = "$($_.State) · $($_.CpuCount)vCPU · $($_.MemoryStartupMB)MB"
                    Checked     = ($_.State -ne 'Running' -and -not (Test-IsOriginVm $_))
                }
            })
            $picked = Show-TuiMultiSelect -Title 'Pick VMs to Start' -Subtitle 'Click or Space to toggle' -Items $items
            if ($null -ne $picked -and $picked.Count -gt 0) {
                Invoke-PowerActionOnTargets -Targets @($picked) -Action 'Start'
            }
        }
    }
}

function Invoke-GenericStopFlow {
    $runningNonOrigin = @($script:VmList | Where-Object { $_.State -ne 'Off' -and -not (Test-IsOriginVm $_) })
    $runningAll       = @($script:VmList | Where-Object { $_.State -ne 'Off' })
    if ($runningAll.Count -eq 0) {
        $msg = 'All VMs are already off — nothing to stop.'
        $script:StatusBanner = [pscustomobject]@{ Text = $msg; Kind = 'Info' }
        Add-ActivityEntry -Level 'INFO' -Message $msg
        return
    }

    $choice = Show-TuiSelectMenu -Title 'Stop VMs' -Subtitle "$($runningAll.Count) active ($($runningNonOrigin.Count) non-Origin)" -Items @(
        @{ Label = "Shut Down All except Origin ($($runningNonOrigin.Count) active)";  Value = 'ShutDownNonOrigin'; Hotkey = '1'; Disabled = ($runningNonOrigin.Count -eq 0); Color = $script:Ansi.FgYellow }
        @{ Label = "Force Stop All except Origin ($($runningNonOrigin.Count) active)"; Value = 'TurnOffNonOrigin';  Hotkey = '2'; Disabled = ($runningNonOrigin.Count -eq 0); Color = $script:Ansi.FgRed }
        @{ Label = 'Pick Specific VMs to Shut Down...';                                Value = 'PickShutDown';      Hotkey = '3'; Color = $script:Ansi.FgCyan }
        @{ Label = 'Pick Specific VMs to Force Stop...';                               Value = 'PickTurnOff';       Hotkey = '4'; Color = $script:Ansi.FgRed }
        @{ Label = "Shut Down ALL Active incl. Origin ($($runningAll.Count))";         Value = 'ShutDownAll';       Hotkey = '5'; Color = $script:Ansi.FgYellow }
    )
    if (-not $choice) { return }

    switch ($choice) {
        'ShutDownNonOrigin' { Invoke-PowerActionOnTargets -Targets $runningNonOrigin -Action 'ShutDown' -RequireConfirm }
        'TurnOffNonOrigin'  { Invoke-PowerActionOnTargets -Targets $runningNonOrigin -Action 'TurnOff' -RequireConfirm }
        'ShutDownAll'       { Invoke-PowerActionOnTargets -Targets $runningAll -Action 'ShutDown' -RequireConfirm }
        'PickShutDown' {
            $items = @($runningAll | ForEach-Object {
                $tag = if (Test-IsOriginVm $_) { ' [ORIGIN]' } else { '' }
                @{ Label = "$($_.Name)$tag"; Value = $_; Description = "State: $($_.State) · Uptime: $($_.Uptime)"; Checked = (-not (Test-IsOriginVm $_)) }
            })
            $picked = Show-TuiMultiSelect -Title 'Pick VMs to Shut Down' -Subtitle 'Select VMs for graceful OS shutdown' -Items $items
            if ($null -ne $picked -and $picked.Count -gt 0) {
                Invoke-PowerActionOnTargets -Targets @($picked) -Action 'ShutDown' -RequireConfirm
            }
        }
        'PickTurnOff' {
            $items = @($runningAll | ForEach-Object {
                $tag = if (Test-IsOriginVm $_) { ' [ORIGIN]' } else { '' }
                @{ Label = "$($_.Name)$tag"; Value = $_; Description = "State: $($_.State) · Uptime: $($_.Uptime)"; Checked = (-not (Test-IsOriginVm $_)) }
            })
            $picked = Show-TuiMultiSelect -Title 'Pick VMs to Force Stop' -Subtitle 'Select VMs to immediately power off' -Items $items
            if ($null -ne $picked -and $picked.Count -gt 0) {
                Invoke-PowerActionOnTargets -Targets @($picked) -Action 'TurnOff' -RequireConfirm
            }
        }
    }
}

function Invoke-GenericCreateFlow {
    $baseName = $script:Config.BaseName
    $choice = Show-TuiSelectMenu -Title 'Create Virtual Machine(s)' -Subtitle 'Choose single VM configuration or batch creation' -Items @(
        @{ Label = 'Create Single VM';           Value = 'Single'; Hotkey = '1'; Color = $script:Ansi.FgGreen; Description = 'Configure name, vCPU, RAM, MAC, switch, GPU-P for 1 new VM.' }
        @{ Label = 'Batch Create Multiple VMs';  Value = 'Batch';  Hotkey = '2'; Color = $script:Ansi.FgCyan;  Description = "Create N new VMs using next free ${baseName}-N indices & unique MACs." }
    )
    if ($choice -eq 'Single') { Invoke-CreateSingleVmFlow }
    elseif ($choice -eq 'Batch') { Invoke-CreateBatchVmFlow }
}

function Invoke-GenericDisksFlow {
    $disksLeaf = Split-Path -Leaf $script:Config.DisksDir
    $choice = Show-TuiSelectMenu -Title 'Disks, Template & GPU Drivers' -Subtitle 'Manage differencing disks, base template, and guest NVIDIA drivers' -Items @(
        @{ Label = 'Relink Orphaned VHDX Disks';          Value = 'Relink';       Hotkey = '1'; Color = $script:Ansi.FgCyan;   Description = "Scan $disksLeaf for unattached .vhdx files & re-register them." }
        @{ Label = 'Stage NVIDIA GPU Drivers into VHDX';  Value = 'NvidiaDriver'; Hotkey = '2'; Color = $script:Ansi.FgGreen;  Description = 'Copy newest host NVIDIA display driver into Origin or an Off VM VHDX.' }
        @{ Label = 'Refresh Template & Rebuild VMs';      Value = 'RefreshTpl';   Hotkey = '3'; Color = $script:Ansi.FgYellow; Description = 'Deletes dependent VMs, refreshes Template from Origin, and recreates them.' }
    )
    switch ($choice) {
        'Relink'       { Invoke-RelinkOrphansFlow }
        'NvidiaDriver' { Invoke-StageNvidiaDriverFlow }
        'RefreshTpl'   { Invoke-RefreshTemplateFlow }
    }
}

function Invoke-GenericWifiFlow {
    $choice = Show-TuiSelectMenu -Title 'Host Wi-Fi (Parsec Optimization)' -Subtitle 'Applies strictly to your host OS Wi-Fi adapter (instant-effect settings only)' -Items @(
        @{ Label = 'View Current Wi-Fi / Parsec Status'; Value = 'Status';   Hotkey = '1'; Color = $script:Ansi.FgCyan;   Description = 'Read-only view of Wi-Fi adapter properties & UDP URO.' }
        @{ Label = 'Optimize Wi-Fi for Parsec';          Value = 'Optimize'; Hotkey = '2'; Color = $script:Ansi.FgGreen;  Description = 'Apply low-latency adapter, power & UDP settings on host.' }
        @{ Label = 'Reset Wi-Fi to Defaults';            Value = 'Reset';    Hotkey = '3'; Color = $script:Ansi.FgYellow; Description = 'Restore original host Wi-Fi & UDP defaults.' }
    )
    switch ($choice) {
        'Status'   { Invoke-WifiStatusFlow }
        'Optimize' { Invoke-WifiParsecFlow -Mode 'Optimize' }
        'Reset'    { Invoke-WifiParsecFlow -Mode 'Reset' }
    }
}

function Show-VmContextPopup {
    $targets = @(Get-TargetVms)
    if ($targets.Count -eq 0) {
        $msg = 'No VM selected.'
        $script:StatusBanner = [pscustomobject]@{ Text = $msg; Kind = 'Warn' }
        Add-ActivityEntry -Level 'WARN' -Message $msg
        return
    }
    $tLabel = if ($targets.Count -eq 1) { "$($targets[0].Name) ($($targets[0].State))" } else { "$($targets.Count) checked VMs" }
    $oneTarget = ($targets.Count -eq 1)

    $choice = Show-TuiSelectMenu -Title $tLabel -Items @(
        @{ Label = 'Start';           Value = 'START';       Hotkey = 'S'; Color = $script:Ansi.FgGreen }
        @{ Label = 'Shut Down';       Value = 'SHUTDOWN';    Hotkey = 'X'; Color = $script:Ansi.FgYellow }
        @{ Label = 'Force Stop';      Value = 'TURNOFF';     Hotkey = 'K'; Color = $script:Ansi.FgRed }
        @{ Label = 'Restart';         Value = 'RESTART';     Hotkey = 'T'; Color = $script:Ansi.FgYellow }
        @{ Label = 'Pause / Resume';  Value = 'PAUSERESUME'; Hotkey = 'P'; Color = $script:Ansi.FgCyan }
        @{ Label = 'Save State';      Value = 'SAVE';        Hotkey = 'V'; Color = $script:Ansi.FgCyan }
        @{ Label = 'Connect Console'; Value = 'CONNECT';     Hotkey = 'C'; Disabled = (-not $oneTarget); Color = $script:Ansi.FgCyan }
        @{ Label = 'Inspect Details'; Value = 'INSPECT';     Hotkey = 'I'; Disabled = (-not $oneTarget); Color = $script:Ansi.FgWhite }
        @{ Label = 'Configure GPU-P'; Value = 'GPUP';        Hotkey = 'G'; Color = $script:Ansi.FgMagenta }
        @{ Label = 'Delete VM(s)';    Value = 'DELETE';      Hotkey = 'D'; Color = $script:Ansi.FgRed }
    )
    if ($choice) { $null = Invoke-DashboardAction $choice }
}

#endregion

#region Main Split-Pane Dashboard Renderer

function Get-DashboardActionSections {
    $targets   = @(Get-TargetVms)
    $noTarget  = ($targets.Count -eq 0)
    $oneTarget = ($targets.Count -eq 1)

    # Trailing '»' clearly marks actions that open a popup menu/dialog vs direct actions
    $selectedActions = @(
        @{ Code = 'START';       Label = '[S] Start';       Color = $script:Ansi.FgGreen;   Disabled = $noTarget;        OpensMenu = $false }
        @{ Code = 'SHUTDOWN';    Label = '[X] Shut Down';   Color = $script:Ansi.FgYellow;  Disabled = $noTarget;        OpensMenu = $false }
        @{ Code = 'TURNOFF';     Label = '[K] Force Stop »';Color = $script:Ansi.FgRed;     Disabled = $noTarget;        OpensMenu = $true  }
        @{ Code = 'RESTART';     Label = '[T] Restart »';   Color = $script:Ansi.FgYellow;  Disabled = $noTarget;        OpensMenu = $true  }
        @{ Code = 'PAUSERESUME'; Label = '[P] Pause/Res';   Color = $script:Ansi.FgCyan;    Disabled = $noTarget;        OpensMenu = $false }
        @{ Code = 'SAVE';        Label = '[V] Save State';  Color = $script:Ansi.FgCyan;    Disabled = $noTarget;        OpensMenu = $false }
        @{ Code = 'CONNECT';     Label = '[C] Connect';     Color = $script:Ansi.FgCyan;    Disabled = (-not $oneTarget);OpensMenu = $false }
        @{ Code = 'INSPECT';     Label = '[I] Inspect »';   Color = $script:Ansi.FgWhite;   Disabled = (-not $oneTarget);OpensMenu = $true  }
        @{ Code = 'GPUP';        Label = '[G] GPU-P »';     Color = $script:Ansi.FgMagenta; Disabled = $noTarget;        OpensMenu = $true  }
        @{ Code = 'DELETE';      Label = '[D] Delete »';    Color = $script:Ansi.FgRed;     Disabled = $noTarget;        OpensMenu = $true  }
    )

    $genericActions = @(
        @{ Code = 'GEN_START';    Label = '[1] Start VMs »';  Color = $script:Ansi.FgGreen;   Disabled = ($script:VmList.Count -eq 0); OpensMenu = $true  }
        @{ Code = 'GEN_STOP';     Label = '[2] Stop VMs »';   Color = $script:Ansi.FgYellow;  Disabled = ($script:VmList.Count -eq 0); OpensMenu = $true  }
        @{ Code = 'PARSEC_LOGIN'; Label = '[3] Parsec Login'; Color = $script:Ansi.FgMagenta; Disabled = $false;                       OpensMenu = $false }
        @{ Code = 'GEN_CREATE';   Label = '[N] Create VM »';  Color = $script:Ansi.FgGreen;   Disabled = $false;                       OpensMenu = $true  }
        @{ Code = 'GEN_DISKS';    Label = '[O] Disks/Tpl »';  Color = $script:Ansi.FgCyan;    Disabled = $false;                       OpensMenu = $true  }
        @{ Code = 'GEN_WIFI';     Label = '[W] Host Wi-Fi »'; Color = $script:Ansi.FgCyan;    Disabled = $false;                       OpensMenu = $true  }
        @{ Code = 'TOGGLEALL';    Label = '[A] Select All';   Color = $script:Ansi.FgWhite;   Disabled = ($script:VmList.Count -eq 0); OpensMenu = $false }
        @{ Code = 'REFRESH';      Label = '[R] Refresh';      Color = $script:Ansi.FgCyan;    Disabled = $false;                       OpensMenu = $false }
        @{ Code = 'QUIT';         Label = '[Q] Quit';         Color = $script:Ansi.FgRed;     Disabled = $false;                       OpensMenu = $false }
    )

    return [pscustomobject]@{
        Selected = $selectedActions
        Generic  = $genericActions
        All      = @($selectedActions + $genericActions)
    }
}

function Get-DashboardActionCatalog {
    return (Get-DashboardActionSections).All
}

function Build-MainDashboardFrame {
    <#
    .SYNOPSIS
        Builds the complete full-screen 2/3 (VMs + Actions) + 1/3 (Live Activity Log) split-pane frame.
        Returns an object with StringBuilder and UiLayout hitboxes (also testable headlessly!).
    #>
    param(
        [int]$Width,
        [int]$Height
    )

    $sb = [System.Text.StringBuilder]::new()

    if ($Width -lt 64 -or $Height -lt 18) {
        $w = [math]::Max(1, $Width)
        $h = [math]::Max(1, $Height)
        $msgLines = @(Wrap-TuiText -Text "Window too small (${w}x${h}) — resize to at least 64x18 (Q / Ctrl+C to quit)" -Width ([math]::Max(4, $w - 2)))
        if ($msgLines.Count -gt $h) { $msgLines = @($msgLines[0..($h - 1)]) }
        $topPad = [int][math]::Floor(($h - $msgLines.Count) / 2)
        for ($r = 0; $r -lt $h; $r++) {
            $mIdx = $r - $topPad
            if ($mIdx -ge 0 -and $mIdx -lt $msgLines.Count) {
                $lineTxt = $msgLines[$mIdx]
                $leftPad = [math]::Max(0, [int][math]::Floor(($w - $lineTxt.Length) / 2))
                $fit = Format-FitText ((' ' * $leftPad) + $lineTxt) $w
                Add-TuiLine $sb ($script:Ansi.FgAccent + $fit)
            } else {
                Add-TuiLine $sb (' ' * $w)
            }
        }
        return [pscustomobject]@{
            Builder = $sb
            Layout  = [pscustomobject]@{
                LeftW          = $w
                RightW         = 0
                VmBoxTopY      = -1
                VmBoxBottomY   = -1
                ActBoxTopY     = -1
                ActBoxBottomY  = -1
                ActCols        = 1
                ActCount       = 0
                SelActCount    = 0
                GenActCount    = 0
                RowToVmIdx     = @{}
                CheckboxX1     = -1
                CheckboxX2     = -1
                ActionHitboxes = @()
                MaxLogScroll   = 0
            }
        }
    }

    $w = $Width
    $h = $Height

    # 1. Top Header Bar (Row 0 — OpenCode style, no clock/time)
    $hs = $script:HostSummary
    $brandPill   = ' hyper-v '
    $titleRest   = if ($hs -and $hs.IsAdmin) { ' vm manager · admin' } else { ' vm manager · non-admin' }
    $usedRam     = if ($hs) { if ($hs.PSObject.Properties['UsedRamGB']) { $hs.UsedRamGB } else { [math]::Max(0.0, [math]::Round($hs.TotalRamGB - $hs.FreeRamGB, 1)) } } else { 0.0 }
    $ramInfo     = if ($hs) { "ram $usedRam/$($hs.TotalRamGB)gb" } else { '' }
    $gpuInfo     = if ($hs -and $hs.GpuPartitionable) { 'gpu-p ready' } elseif ($hs -and -not $hs.IsAdmin) { 'gpu-p admin' } else { 'gpu-p n/a' }
    $wifiInfo    = if ($script:WifiNeedsResetAdapter) { 'wifi parsec' } else { 'wifi default' }
    $rightPlain  = "$ramInfo · $gpuInfo · $wifiInfo  "
    $leftLen     = 1 + $brandPill.Length + $titleRest.Length
    $padGap      = [math]::Max(1, $w - $leftLen - $rightPlain.Length)

    if (($leftLen + 1 + $rightPlain.Length) -le $w) {
        $hdrStr = $script:Ansi.BgHeader + ' ' +
            $script:Ansi.BgAccent + $script:Ansi.Bold + $script:Ansi.FgBlack + $brandPill +
            $script:Ansi.Reset + $script:Ansi.BgHeader + $script:Ansi.FgLightGray + $titleRest +
            (' ' * $padGap) +
            $script:Ansi.FgGray + "$ramInfo · " +
            $(if ($hs -and $hs.GpuPartitionable) { $script:Ansi.FgGreen } else { $script:Ansi.FgGray }) + $gpuInfo +
            $script:Ansi.FgGray + ' · ' +
            $(if ($script:WifiNeedsResetAdapter) { $script:Ansi.FgAccent } else { $script:Ansi.FgGray }) + "$wifiInfo  "
        Add-TuiLine $sb $hdrStr
    } else {
        $hdrCompact = Format-FitText (" $brandPill$titleRest") $w
        Add-TuiLine $sb ($script:Ansi.BgHeader + $script:Ansi.Bold + $script:Ansi.FgAccent + $hdrCompact)
    }

    # Split-pane geometry: Left 2/3, Right 1/3
    $bodyH  = $h - 2 # Rows 1 .. (h - 2)
    $rightW = [math]::Max(26, [int][math]::Floor($w / 3))
    $leftW  = $w - $rightW

    # Left vertical split: VM Table (top) + 2-Section Actions Box (bottom)
    # Dynamically size columns from the longest label so action buttons NEVER get cut off!
    $sections     = Get-DashboardActionSections
    $selActions   = @($sections.Selected)
    $genActions   = @($sections.Generic)
    $actions      = @($sections.All)
    $leftInnerW   = $leftW - 2
    $maxLblLen    = ($actions | ForEach-Object { $_.Label.Length } | Measure-Object -Maximum).Maximum
    $minCellW     = $maxLblLen + 3 # " " + Label + " " + 1-col gap
    $actCols      = [math]::Max(2, [math]::Min(5, [int][math]::Floor(($leftInnerW - 1) / $minCellW)))
    $selRows      = [int][math]::Ceiling($selActions.Count / [double]$actCols)
    $genRows      = [int][math]::Ceiling($genActions.Count / [double]$actCols)
    $actNeedRows  = $selRows + 1 + $genRows # Selected rows + 1 divider + Generic rows
    $maxActH      = [math]::Max(6, $bodyH - 6) # Always keep at least 6 rows for VM table
    $actionsH     = [math]::Min($actNeedRows + 2, $maxActH)
    $vmH          = $bodyH - $actionsH

    $vmBorderColor  = if ($script:ActivePane -eq 'VMs')     { $script:Ansi.FgAccent } else { $script:Ansi.FgBorder }
    $actBorderColor = if ($script:ActivePane -eq 'Actions') { $script:Ansi.FgAccent } else { $script:Ansi.FgBorder }
    $logBorderColor = if ($script:ActivePane -eq 'Log')     { $script:Ansi.FgAccent } else { $script:Ansi.FgBorder }

    # ================= BUILD LEFT PANE ($bodyH lines, width $leftW) =================
    $leftLines = [System.Collections.Generic.List[string]]::new()

    # --- Top-Left Box: Virtual Machines ($vmH lines) ---
    $runCount = @($script:VmList | Where-Object { $_.State -eq 'Running' }).Count
    $offCount = @($script:VmList | Where-Object { $_.State -eq 'Off' }).Count
    $selCount = $script:SelectedIds.Count
    $vmTitle  = "virtual machines"
    $vmTag    = "$runCount running · $offCount off" + $(if ($selCount -gt 0) { " · $selCount checked" } else { '' })
    [void]$leftLines.Add((Format-BoxTop -Title $vmTitle -Width $leftW -BorderColor $vmBorderColor -TitleColor ($script:Ansi.Bold + $script:Ansi.FgWhite) -RightTag $vmTag))

    # Responsive proportional columns inside $leftInnerW (exact fit down to width 64)
    $showCpu    = ($leftInnerW -ge 34)
    $showRam    = ($leftInnerW -ge 42)
    $showGpu    = ($leftInnerW -ge 48)
    $showDisk   = ($leftInnerW -ge 54)
    $showUptime = ($leftInnerW -ge 78)
    $showNet    = ($leftInnerW -ge 94)
    $wPtr   = 2
    $wSel   = 4
    $wState = 10
    $wCpu   = if ($showCpu)    { 8 } else { 0 }
    $wRam   = if ($showRam)    { 8 } else { 0 }
    $wGpu   = if ($showGpu)    { 6 } else { 0 }
    $wUp    = if ($showUptime) { 10 } else { 0 }
    $wNet   = if ($showNet)    { 16 } else { 0 }
    $wDisk  = if ($showDisk)   { if ($leftInnerW -ge 64) { 8 } else { 5 } } else { 0 }
    $fixedW = $wPtr + $wSel + $wState + $wCpu + $wRam + $wUp + $wGpu + $wNet + $wDisk
    $wName  = [math]::Max(4, $leftInnerW - $fixedW)

    $colHdr = (' ' * $wPtr) +
        (Format-FitText ' ' $wSel) +
        (Format-FitText 'name' $wName) +
        (Format-FitText 'state' $wState) +
        $(if ($showCpu)    { Format-FitText 'cpu' $wCpu } else { '' }) +
        $(if ($showRam)    { Format-FitText 'ram(mb)' $wRam } else { '' }) +
        $(if ($showUptime) { Format-FitText 'uptime' $wUp } else { '' }) +
        $(if ($showGpu)    { Format-FitText 'gpu-p' $wGpu } else { '' }) +
        $(if ($showNet)    { Format-FitText 'ip / mac' $wNet } else { '' }) +
        $(if ($showDisk)   { Format-FitText 'disk' $wDisk } else { '' })
    [void]$leftLines.Add((Format-BoxRow -RenderedInner ($script:Ansi.BgHeader + $script:Ansi.FgGray + (Format-FitText $colHdr $leftInnerW)) -BorderColor $vmBorderColor))

    $vmDataRows   = [math]::Max(1, $vmH - 3)
    $vmStartRowY  = 3 # Row 0 = Header, Row 1 = VM Box Top, Row 2 = VM Col Header, Row 3 = first VM
    if ($script:Cursor -lt $script:Scroll) { $script:Scroll = $script:Cursor }
    if ($script:Cursor -ge ($script:Scroll + $vmDataRows)) { $script:Scroll = $script:Cursor - $vmDataRows + 1 }
    $maxVmScroll = [math]::Max(0, $script:VmList.Count - $vmDataRows)
    $script:Scroll = [math]::Max(0, [math]::Min($script:Scroll, $maxVmScroll))

    $rowToVmIdx = @{}
    $vmRendered = 0
    if ($script:VmList.Count -eq 0) {
        $emptyMsg = if ($hs -and -not $hs.IsAdmin) {
            '  no vms visible (run as administrator for hyper-v)'
        } else {
            '  no hyper-v vms found · click [N] Create VM below'
        }
        [void]$leftLines.Add((Format-BoxRow -RenderedInner ($script:Ansi.FgGray + (Format-FitText $emptyMsg $leftInnerW)) -BorderColor $vmBorderColor))
        $vmRendered = 1
    } else {
        for ($i = $script:Scroll; $i -lt $script:VmList.Count -and $vmRendered -lt $vmDataRows; $i++) {
            $vm = $script:VmList[$i]
            $isCur = ($i -eq $script:Cursor)
            $isChk = $script:SelectedIds.Contains($vm.Id)
            $rowToVmIdx[$vmStartRowY + $vmRendered] = $i

            $chk   = if ($isChk) { '[x]' } else { '[ ]' }
            $vName = if ($vm.DuplicateName) { "$($vm.Name) [dup]" } else { $vm.Name }
            $cpuTx = "$($vm.CpuCount)v/$($vm.CpuUsage)%"
            $ramTx = if ($vm.State -eq 'Running') { "$($vm.MemoryAssignedMB)" } else { "$($vm.MemoryStartupMB)*" }
            $gpuTx = if ($vm.HasGpuP) { 'yes' } else { 'no' }
            $netTx = if ($vm.IpAddress -ne '-') { $vm.IpAddress } else { $vm.MacAddress }
            $isParsecWait = ($vm.State -eq 'Running') -and ($vm.PSObject.Properties['WaitingForParsec'] -and [bool]$vm.WaitingForParsec)
            $isSetup      = (-not $isParsecWait) -and ($vm.State -eq 'Running') -and ($vm.PSObject.Properties['IsSettingUp'] -and [bool]$vm.IsSettingUp)
            $stateText    = if ($isParsecWait) { '⚠ Parsec' } elseif ($isSetup) { 'setup' } else { $vm.State.ToLowerInvariant() }
            $flashBright  = (([int][math]::Floor($script:AnimFrame / 4)) % 2) -eq 0
            $flashRedAnsi = if ($flashBright) { "$($script:Ansi.Bold)$($script:ESC)[38;2;255;85;85m" } else { "$($script:ESC)[38;2;130;38;44m" }
            $stateColor = switch ($vm.State) {
                'Running'  { if ($isParsecWait) { $flashRedAnsi } elseif ($isSetup) { $script:Ansi.FgYellow } else { $script:Ansi.FgGreen } }
                'Off'      { $script:Ansi.FgGray }
                'Saved'    { $script:Ansi.FgYellow }
                'Paused'   { $script:Ansi.FgYellow }
                default    { $script:Ansi.FgCyan }
            }
            $diskColor = if ($vm.DiskHealth -eq 'OK') { $script:Ansi.FgGreen } else { $script:Ansi.FgRed }

            if ($isCur) {
                $selBg = if ($script:ActivePane -eq 'VMs') { $script:Ansi.BgSelect } else { $script:Ansi.BgButton }
                $barFg = if ($script:ActivePane -eq 'VMs') { $script:Ansi.FgAccent } else { $script:Ansi.FgGray }
                $stateRendered = if ($isParsecWait) {
                    $selBg + $flashRedAnsi + (Format-FitText $stateText $wState) + $script:Ansi.Reset + $selBg
                } elseif ($isSetup) {
                    Format-ShimmerText -Text 'setup' -Width $wState -Frame $script:AnimFrame -BgAnsi $selBg -Palette 'Amber'
                } elseif ($vm.State -eq 'Running') {
                    Format-ShimmerText -Text $stateText -Width $wState -Frame $script:AnimFrame -BgAnsi $selBg -Palette 'Green'
                } else {
                    $selBg + $stateColor + (Format-FitText $stateText $wState)
                }
                $inner = $selBg + $barFg + '▌ ' +
                    $(if ($isChk) { $script:Ansi.FgAccent } else { $script:Ansi.FgGray }) + (Format-FitText $chk $wSel) +
                    $script:Ansi.Bold + $script:Ansi.FgWhite + (Format-FitText $vName $wName) +
                    $script:Ansi.Reset + $stateRendered +
                    $(if ($showCpu)    { $script:Ansi.FgLightGray + (Format-FitText $cpuTx $wCpu) } else { '' }) +
                    $(if ($showRam)    { $script:Ansi.FgLightGray + (Format-FitText $ramTx $wRam) } else { '' }) +
                    $(if ($showUptime) { $script:Ansi.FgLightGray + (Format-FitText $vm.Uptime $wUp) } else { '' }) +
                    $(if ($showGpu)    { $(if ($vm.HasGpuP) { $script:Ansi.FgGreen } else { $script:Ansi.FgGray }) + (Format-FitText $gpuTx $wGpu) } else { '' }) +
                    $(if ($showNet)    { $script:Ansi.FgLightGray + (Format-FitText $netTx $wNet) } else { '' }) +
                    $(if ($showDisk)   { $diskColor + (Format-FitText $vm.DiskHealth.ToLowerInvariant() $wDisk) } else { '' })
                [void]$leftLines.Add((Format-BoxRow -RenderedInner $inner -BorderColor $vmBorderColor))
            } else {
                $isHoverVm = ($i -eq $script:HoverVmIdx)
                $rowBg     = if ($isHoverVm) { $script:Ansi.BgRowHover } else { $script:Ansi.BgPanel }
                $nameColor = if ($isChk) { $script:Ansi.FgAccent } elseif ($isHoverVm -or $vm.IsManaged) { $script:Ansi.FgWhite } else { $script:Ansi.FgLightGray }
                $stateRendered = if ($isParsecWait) {
                    $rowBg + $flashRedAnsi + (Format-FitText $stateText $wState) + $script:Ansi.Reset + $rowBg
                } elseif ($isSetup) {
                    Format-ShimmerText -Text 'setup' -Width $wState -Frame $script:AnimFrame -BgAnsi $rowBg -Palette 'Amber'
                } elseif ($vm.State -eq 'Running') {
                    Format-ShimmerText -Text $stateText -Width $wState -Frame $script:AnimFrame -BgAnsi $rowBg -Palette 'Green'
                } else {
                    $rowBg + $stateColor + (Format-FitText $stateText $wState)
                }
                $inner = $rowBg + '  ' +
                    $(if ($isChk) { $script:Ansi.FgAccent } elseif ($isHoverVm) { $script:Ansi.FgGray } else { $script:Ansi.FgBorder }) + (Format-FitText $chk $wSel) +
                    $nameColor + (Format-FitText $vName $wName) +
                    $stateRendered +
                    $(if ($showCpu)    { $script:Ansi.FgLightGray + (Format-FitText $cpuTx $wCpu) } else { '' }) +
                    $(if ($showRam)    { $script:Ansi.FgLightGray + (Format-FitText $ramTx $wRam) } else { '' }) +
                    $(if ($showUptime) { $script:Ansi.FgLightGray + (Format-FitText $vm.Uptime $wUp) } else { '' }) +
                    $(if ($showGpu)    { $(if ($vm.HasGpuP) { $script:Ansi.FgGreen } else { $script:Ansi.FgGray }) + (Format-FitText $gpuTx $wGpu) } else { '' }) +
                    $(if ($showNet)    { $script:Ansi.FgGray + (Format-FitText $netTx $wNet) } else { '' }) +
                    $(if ($showDisk)   { $diskColor + (Format-FitText $vm.DiskHealth.ToLowerInvariant() $wDisk) } else { '' })
                [void]$leftLines.Add((Format-BoxRow -RenderedInner $inner -BorderColor $vmBorderColor))
            }
            $vmRendered++
        }
    }
    while ($vmRendered -lt $vmDataRows) {
        [void]$leftLines.Add((Format-BoxRow -RenderedInner (' ' * $leftInnerW) -BorderColor $vmBorderColor))
        $vmRendered++
    }
    [void]$leftLines.Add((Format-BoxBottom -Width $leftW -BorderColor $vmBorderColor -Hint 'click row · click [ ] to select · right-click for actions'))

    # --- Bottom-Left Box: 2-Section Actions Selector ($actionsH lines) ---
    $targets   = @(Get-TargetVms)
    $tLabel    = if ($targets.Count -eq 0) { 'none' } elseif ($targets.Count -eq 1) { $targets[0].Name } else { "$($targets.Count) checked" }
    [void]$leftLines.Add((Format-BoxTop -Title 'selected vm' -Width $leftW -BorderColor $actBorderColor -TitleColor ($script:Ansi.Bold + $script:Ansi.FgWhite) -RightTag $tLabel))

    $actVisRows   = [math]::Max(1, $actionsH - 2)
    $actStartRowY = 1 + $vmH + 1 # Header (1) + VM Box ($vmH) + Actions Top Border (1)
    if ($script:ActionCursor -lt 0) { $script:ActionCursor = 0 }
    if ($script:ActionCursor -ge $actions.Count) { $script:ActionCursor = $actions.Count - 1 }

    # Build logical row list: Selected VM rows, Divider row, Generic Actions rows
    $logicalRows = [System.Collections.Generic.List[object]]::new()
    for ($r = 0; $r -lt $selRows; $r++) {
        [void]$logicalRows.Add([pscustomobject]@{ Kind = 'Buttons'; Source = $selActions; LocalRow = $r; BaseIdx = 0 })
    }
    [void]$logicalRows.Add([pscustomobject]@{ Kind = 'Divider'; Title = 'generic & host' })
    for ($r = 0; $r -lt $genRows; $r++) {
        [void]$logicalRows.Add([pscustomobject]@{ Kind = 'Buttons'; Source = $genActions; LocalRow = $r; BaseIdx = $selActions.Count })
    }

    $curLogicalRow = if ($script:ActionCursor -lt $selActions.Count) {
        [int][math]::Floor($script:ActionCursor / $actCols)
    } else {
        $selRows + 1 + [int][math]::Floor(($script:ActionCursor - $selActions.Count) / $actCols)
    }
    if ($curLogicalRow -lt $script:ActionScrollRow) { $script:ActionScrollRow = $curLogicalRow }
    if ($curLogicalRow -ge ($script:ActionScrollRow + $actVisRows)) { $script:ActionScrollRow = $curLogicalRow - $actVisRows + 1 }
    $maxActScroll = [math]::Max(0, $logicalRows.Count - $actVisRows)
    $script:ActionScrollRow = [math]::Max(0, [math]::Min($script:ActionScrollRow, $maxActScroll))

    $availBtnsW = [math]::Max($actCols * 6, $leftInnerW - $actCols - 1)
    $baseBtnW   = [int][math]::Floor($availBtnsW / $actCols)
    $remBtnW    = $availBtnsW % $actCols
    $actionHitboxes = [System.Collections.Generic.List[object]]::new()

    $actRendered = 0
    for ($lrIdx = $script:ActionScrollRow; $lrIdx -lt $logicalRows.Count -and $actRendered -lt $actVisRows; $lrIdx++) {
        $lRow = $logicalRows[$lrIdx]
        $screenY = $actStartRowY + $actRendered

        if ($lRow.Kind -eq 'Divider') {
            [void]$leftLines.Add((Format-BoxDivider -Title $lRow.Title -Width $leftW -BorderColor $actBorderColor -TitleColor ($script:Ansi.Bold + $script:Ansi.FgLightGray)))
            $actRendered++
            continue
        }

        $rowSb = [System.Text.StringBuilder]::new()
        [void]$rowSb.Append(' ')
        $usedCols = 1

        for ($gc = 0; $gc -lt $actCols; $gc++) {
            $localIdx = ($lRow.LocalRow * $actCols) + $gc
            if ($localIdx -ge $lRow.Source.Count) { break }
            $act  = $lRow.Source[$localIdx]
            $aIdx = $lRow.BaseIdx + $localIdx
            $isFocusedAct = ($script:ActivePane -eq 'Actions' -and $aIdx -eq $script:ActionCursor)
            $isHoverAct   = (-not $act.Disabled -and $aIdx -eq $script:HoverActionIdx)

            $btnW = $baseBtnW + $(if ($gc -lt $remBtnW) { 1 } else { 0 })
            $lbl  = Format-FitText (' ' + $act.Label) $btnW
            $x1   = 1 + $usedCols
            $x2   = $x1 + $btnW - 1

            if ($isFocusedAct) {
                [void]$rowSb.Append($script:Ansi.BgAccent + $script:Ansi.Bold + $script:Ansi.FgBlack + $lbl + $script:Ansi.Reset + $script:Ansi.BgPanel + ' ')
            } elseif ($act.Disabled) {
                [void]$rowSb.Append($script:Ansi.BgHeader + $script:Ansi.FgBorder + $lbl + $script:Ansi.Reset + $script:Ansi.BgPanel + ' ')
            } elseif ($isHoverAct) {
                if ($lbl -match '^ (\[[^\]]+\])(.*)$') {
                    $kPart = $matches[1]
                    $tPart = $matches[2]
                    [void]$rowSb.Append($script:Ansi.BgHover + ' ' + $script:Ansi.Bold + $script:Ansi.FgAccent + $kPart + $script:Ansi.FgWhite + $tPart + $script:Ansi.Reset + $script:Ansi.BgPanel + ' ')
                } else {
                    [void]$rowSb.Append($script:Ansi.BgHover + $script:Ansi.Bold + $script:Ansi.FgWhite + $lbl + $script:Ansi.Reset + $script:Ansi.BgPanel + ' ')
                }
            } else {
                # OpenCode keycap styling: dim accent key, clean semantic label
                if ($lbl -match '^ (\[[^\]]+\])(.*)$') {
                    $kPart = $matches[1]
                    $tPart = $matches[2]
                    [void]$rowSb.Append($script:Ansi.BgButton + ' ' + $script:Ansi.FgAccent + $kPart + $act.Color + $tPart + $script:Ansi.Reset + $script:Ansi.BgPanel + ' ')
                } else {
                    [void]$rowSb.Append($script:Ansi.BgButton + $act.Color + $lbl + $script:Ansi.Reset + $script:Ansi.BgPanel + ' ')
                }
            }

            [void]$actionHitboxes.Add([pscustomobject]@{
                Y        = $screenY
                X1       = $x1
                X2       = $x2
                Index    = $aIdx
                Code     = $act.Code
                Disabled = $act.Disabled
            })
            $usedCols += $btnW + 1
        }

        if ($usedCols -lt $leftInnerW) {
            [void]$rowSb.Append(' ' * ($leftInnerW - $usedCols))
        }
        [void]$leftLines.Add((Format-BoxRow -RenderedInner $rowSb.ToString() -BorderColor $actBorderColor))
        $actRendered++
    }
    while ($actRendered -lt $actVisRows) {
        [void]$leftLines.Add((Format-BoxRow -RenderedInner (' ' * $leftInnerW) -BorderColor $actBorderColor))
        $actRendered++
    }
    [void]$leftLines.Add((Format-BoxBottom -Width $leftW -BorderColor $actBorderColor -Hint '» opens popup · click action · tab switch pane'))

    # ================= BUILD RIGHT PANE: LIVE ACTIVITY LOG (1/3 width, $bodyH lines) =================
    $rightLines  = [System.Collections.Generic.List[string]]::new()
    $rightInnerW = $rightW - 2
    $logTextW    = [math]::Max(10, $rightInnerW - 2)
    $logVisRows  = [math]::Max(1, $bodyH - 2)

    $wrappedLog = [System.Collections.Generic.List[object]]::new()
    if ($script:ActivityLog.Count -eq 0) {
        [void]$wrappedLog.Add([pscustomobject]@{ Text = '· ready'; Color = $script:Ansi.FgGray })
    } else {
        foreach ($entry in $script:ActivityLog) {
            $col = $script:Ansi.FgLightGray
            if ($entry.StartsWith('×'))     { $col = $script:Ansi.FgRed }
            elseif ($entry.StartsWith('▲')) { $col = $script:Ansi.FgYellow }
            elseif ($entry.StartsWith('•')) { $col = $script:Ansi.FgGreen }
            elseif ($entry.StartsWith('·')) { $col = $script:Ansi.FgGray }

            foreach ($wl in @(Wrap-TuiText -Text $entry -Width $logTextW)) {
                [void]$wrappedLog.Add([pscustomobject]@{ Text = $wl; Color = $col })
            }
        }
    }

    $maxLogScroll = [math]::Max(0, $wrappedLog.Count - $logVisRows)
    if ($script:LogAutoFollow) {
        $script:LogScroll = $maxLogScroll
    } else {
        if ($script:LogScroll -gt $maxLogScroll) { $script:LogScroll = $maxLogScroll; $script:LogAutoFollow = $true }
        if ($script:LogScroll -lt 0) { $script:LogScroll = 0 }
    }

    $logTag = if ($script:LogAutoFollow) { 'live' } else { "$($script:LogScroll + 1)/$($wrappedLog.Count)" }
    [void]$rightLines.Add((Format-BoxTop -Title 'activity' -Width $rightW -BorderColor $logBorderColor -TitleColor ($script:Ansi.Bold + $script:Ansi.FgWhite) -RightTag $logTag))

    for ($lr = 0; $lr -lt $logVisRows; $lr++) {
        $lIdx = $script:LogScroll + $lr
        if ($lIdx -lt $wrappedLog.Count) {
            $item = $wrappedLog[$lIdx]
            $cell = ' ' + $item.Color + (Format-FitText $item.Text $logTextW) + $script:Ansi.Reset + $script:Ansi.BgPanel + ' '
            [void]$rightLines.Add((Format-BoxRow -RenderedInner $cell -BorderColor $logBorderColor))
        } else {
            [void]$rightLines.Add((Format-BoxRow -RenderedInner (' ' * $rightInnerW) -BorderColor $logBorderColor))
        }
    }
    [void]$rightLines.Add((Format-BoxBottom -Width $rightW -BorderColor $logBorderColor -Hint 'wheel scroll · l expand'))

    # ================= STITCH LEFT + RIGHT PANES =================
    for ($r = 0; $r -lt $bodyH; $r++) {
        Add-TuiLine $sb ($leftLines[$r] + $rightLines[$r])
    }

    # 3. Bottom Status & Hint Bar (Row $h - 1 — OpenCode minimal footer)
    $stDot = switch ($script:StatusBanner.Kind) {
        'Ok'    { '• ' }
        'Warn'  { '▲ ' }
        'Error' { '× ' }
        default { '· ' }
    }
    $stColor = switch ($script:StatusBanner.Kind) {
        'Ok'    { $script:Ansi.FgGreen }
        'Warn'  { $script:Ansi.FgYellow }
        'Error' { $script:Ansi.FgRed }
        default { $script:Ansi.FgLightGray }
    }
    $hintRight = ' tab pane · q / ctrl+c quit '
    $statusW   = [math]::Max(10, $w - $hintRight.Length)
    $statusStr = Format-FitText ("  $stDot" + $script:StatusBanner.Text) $statusW
    Add-TuiLine $sb ($script:Ansi.BgHeader + $stColor + $statusStr + $script:Ansi.FgGray + (Format-FitText $hintRight ($w - $statusW)))

    $layout = [pscustomobject]@{
        LeftW          = $leftW
        RightW         = $rightW
        VmBoxTopY      = 1
        VmBoxBottomY   = $vmH
        ActBoxTopY     = 1 + $vmH
        ActBoxBottomY  = $bodyH
        ActCols        = $actCols
        ActCount       = $actions.Count
        SelActCount    = $selActions.Count
        GenActCount    = $genActions.Count
        RowToVmIdx     = $rowToVmIdx
        CheckboxX1     = 3
        CheckboxX2     = 6
        ActionHitboxes = @($actionHitboxes)
        MaxLogScroll   = $maxLogScroll
    }

    return [pscustomobject]@{
        Builder = $sb
        Layout  = $layout
    }
}

function Move-ActionGridCursor {
    param(
        [int]$Current,
        [ValidateSet('LeftArrow','RightArrow','UpArrow','DownArrow')][string]$Direction,
        [int]$Cols,
        [int]$SelCount,
        [int]$GenCount
    )
    $total = $SelCount + $GenCount
    if ($total -le 0) { return 0 }
    if ($Cols -lt 1)  { $Cols = 1 }
    if ($Current -lt 0 -or $Current -ge $total) { $Current = 0 }

    if ($Direction -eq 'LeftArrow')  { return (($Current - 1 + $total) % $total) }
    if ($Direction -eq 'RightArrow') { return (($Current + 1) % $total) }

    # Build section-aware visual rows so Up/Down stay in the same column across the divider
    $rows = [System.Collections.Generic.List[object]]::new()
    for ($i = 0; $i -lt $SelCount; $i += $Cols) {
        $end = [math]::Min($SelCount - 1, $i + $Cols - 1)
        [void]$rows.Add(@($i..$end))
    }
    for ($i = 0; $i -lt $GenCount; $i += $Cols) {
        $start = $SelCount + $i
        $end   = [math]::Min($total - 1, $start + $Cols - 1)
        [void]$rows.Add(@($start..$end))
    }
    if ($rows.Count -eq 0) { return 0 }

    $curR = 0; $curC = 0
    for ($r = 0; $r -lt $rows.Count; $r++) {
        $idx = [array]::IndexOf($rows[$r], $Current)
        if ($idx -ge 0) { $curR = $r; $curC = $idx; break }
    }

    $nextR = if ($Direction -eq 'UpArrow') {
        ($curR - 1 + $rows.Count) % $rows.Count
    } else {
        ($curR + 1) % $rows.Count
    }
    $targetRow = $rows[$nextR]
    $nextC = [math]::Min($curC, $targetRow.Count - 1)
    return [int]$targetRow[$nextC]
}

function Render-MainDashboard {
    $size = Get-TuiSize
    $frame = Build-MainDashboardFrame -Width $size.Width -Height $size.Height
    $script:UiLayout = $frame.Layout
    Write-TuiBuffer $frame.Builder
}

#endregion

#region Auto Wi-Fi Lifecycle

function Invoke-StartupTasksParallel {
    <#
    .SYNOPSIS
        Runs all startup tasks concurrently:
          1. Auto Wi-Fi Parsec check / optimization (unless -SkipAutoWifi or non-admin)
          2. Host hardware & GPU-P summary
          3. Initial Hyper-V VM inventory (disks, NICs, GPU-P, KVP, Parsec .waiting)
    #>
    Show-TuiBusyOverlay -Title 'Starting VM Manager' -Message 'Running Wi-Fi optimization, host check, and Hyper-V inventory in parallel (0/3 done)...'

    $startupTasks = @(
        @{
            Key         = 'Wifi'
            Label       = 'Wi-Fi Optimization'
            Argument    = @{ SkipAutoWifi = [bool]$SkipAutoWifi }
            ScriptBlock = {
                param($a)
                if ($a.SkipAutoWifi) {
                    return [pscustomobject]@{ Kind = 'Skipped'; Adapter = $null; Result = $null; Message = 'Auto Wi-Fi optimization skipped (-SkipAutoWifi).' }
                }
                if (-not (Test-IsAdministrator)) {
                    return [pscustomobject]@{ Kind = 'Warn'; Adapter = $null; Result = $null; Message = 'Skipped auto Wi-Fi optimization (Administrator privileges required).' }
                }
                $adapter = Get-PrimaryWifiAdapterName
                if (-not $adapter) {
                    return [pscustomobject]@{ Kind = 'Info'; Adapter = $null; Result = $null; Message = 'No Wi-Fi adapter detected; skipping auto Wi-Fi optimization.' }
                }
                if (Test-WifiParsecOptimized -AdapterName $adapter) {
                    return [pscustomobject]@{ Kind = 'AlreadyOptimized'; Adapter = $adapter; Result = $null; Message = "Wi-Fi '$adapter' is already optimized for Parsec (skipped restart)." }
                }
                $res = Invoke-WifiParsecProfile -Mode 'Optimize' -AdapterName $adapter -DisableBackgroundScan $false
                return [pscustomobject]@{ Kind = 'Applied'; Adapter = $adapter; Result = $res; Message = $res.Message }
            }
        }
        @{
            Key         = 'Host'
            Label       = 'Host Hardware'
            Argument    = $null
            ScriptBlock = { param($a) Get-HostHardwareSummary }
        }
        @{
            Key         = 'Inventory'
            Label       = 'Hyper-V Inventory'
            Argument    = $null
            ScriptBlock = {
                param($a)
                $inv = Get-ManagedVmInventory
                [pscustomobject]@{ Inventory = $inv; OriginHost = $script:KnownOriginGuestHostName }
            }
        }
    )

    $entries = Invoke-ParallelBackendTasks -Tasks $startupTasks -ThrottleLimit 3 -OnTaskComplete {
        param($entry, $done, $tot)
        Show-TuiBusyOverlay -Title 'Starting VM Manager' -Message "Startup tasks in parallel ($done/$tot done — finished $($entry.Label))..."
    }

    # 1. Apply Host + Inventory results first
    $hostData = $entries[1].Result
    $invPack  = $entries[2].Result
    $invRes   = if ($invPack -and $invPack.PSObject.Properties['Inventory']) { $invPack.Inventory } else { Convert-ParallelEntryToOpResult $entries[2] }
    $origHost = if ($invPack -and $invPack.PSObject.Properties['OriginHost']) { [string]$invPack.OriginHost } else { '' }
    Apply-InventoryRefreshResult -HostSummaryData $hostData -InventoryResult $invRes -OriginHostName $origHost

    # 2. Apply Wi-Fi result
    $wifiPack = $entries[0].Result
    if ($null -eq $wifiPack) {
        $wErr = if ($entries[0].Error) { "Auto Wi-Fi check failed: $($entries[0].Error)" } else { 'Auto Wi-Fi check returned no result.' }
        Add-ActivityEntry -Level 'WARN' -Message $wErr
    } else {
        switch ($wifiPack.Kind) {
            'Skipped'          { Add-ActivityEntry -Level 'INFO' -Message $wifiPack.Message }
            'Info'             { Add-ActivityEntry -Level 'INFO' -Message $wifiPack.Message }
            'Warn'             { Add-ActivityEntry -Level 'WARN' -Message $wifiPack.Message }
            'AlreadyOptimized' {
                $script:WifiNeedsResetAdapter = $wifiPack.Adapter
                $script:StatusBanner = [pscustomobject]@{ Text = $wifiPack.Message; Kind = 'Ok' }
                Add-ActivityEntry -Level 'OK' -Message $wifiPack.Message
            }
            'Applied' {
                if ($wifiPack.Result -and $wifiPack.Result.Success) {
                    $script:WifiNeedsResetAdapter = $wifiPack.Adapter
                }
                if ($wifiPack.Result) {
                    Set-StatusFromResult $wifiPack.Result
                }
            }
        }
    }
}

function Invoke-AutoWifiShutdown {
    param([string]$Reason = 'Exiting')
    if (-not $script:WifiNeedsResetAdapter) { return }
    if (-not (Test-IsAdministrator)) { return }

    $adapter = $script:WifiNeedsResetAdapter
    $script:WifiNeedsResetAdapter = $null
    try {
        Show-TuiBusyOverlay -Title "Restoring Wi-Fi Defaults ($Reason)" -Message "Resetting '$adapter' & network stack to defaults (please wait ~3-5s)..."
    } catch { }
    $null = Invoke-WifiParsecProfile -Mode 'Reset' -AdapterName $adapter
}

#endregion

#region Main Event Loop

function Invoke-DashboardAction {
    param([string]$ActionCode)
    $targets    = @(Get-TargetVms)
    $managedVms = @($script:VmList | Where-Object { $_.IsManaged })

    switch ($ActionCode) {
        'START'       { Invoke-PowerActionOnTargets -Targets $targets -Action 'Start' }
        'SHUTDOWN'    { Invoke-PowerActionOnTargets -Targets $targets -Action 'ShutDown' }
        'TURNOFF'     { Invoke-PowerActionOnTargets -Targets $targets -Action 'TurnOff' -RequireConfirm }
        'RESTART'     { Invoke-PowerActionOnTargets -Targets $targets -Action 'Restart' -RequireConfirm }
        'SAVE'        { Invoke-PowerActionOnTargets -Targets $targets -Action 'Save' }
        'PAUSERESUME' {
            if ($targets.Count -eq 0) {
                $script:StatusBanner = [pscustomobject]@{ Text = 'No VM selected.'; Kind = 'Warn' }
                Add-ActivityEntry -Level 'WARN' -Message 'No VM selected for Pause/Resume.'
            } elseif ($targets.Count -eq 1) {
                $act = if ($targets[0].State -eq 'Paused') { 'Resume' } else { 'Pause' }
                Invoke-PowerActionOnTargets -Targets @($targets[0]) -Action $act
            } else {
                $totPr = $targets.Count
                Show-TuiBusyOverlay -Title "Pause / Resume ($totPr VMs)" -Message "Running Pause/Resume on $totPr VMs in parallel (0/$totPr done)..."
                $prTasks = @($targets | ForEach-Object {
                    $act = if ($_.State -eq 'Paused') { 'Resume' } else { 'Pause' }
                    @{
                        Key         = $_.Id.ToString()
                        Label       = $_.Name
                        Argument    = @{ VMId = $_.Id; Action = $act }
                        ScriptBlock = { param($a) Invoke-VmPowerAction -VMId $a.VMId -Action $a.Action }
                    }
                })
                $prEntries = Invoke-ParallelBackendTasks -Tasks $prTasks -ThrottleLimit 6 -OnTaskComplete {
                    param($entry, $done, $tot)
                    Show-TuiBusyOverlay -Title "Pause / Resume ($tot VMs)" -Message "Running in parallel ($done/$tot done — finished '$($entry.Label)')..."
                }
                $okCount = 0; $failCount = 0
                foreach ($entry in $prEntries) {
                    $res = Convert-ParallelEntryToOpResult $entry
                    Set-StatusFromResult $res
                    if ($res.Success) { $okCount++ } else { $failCount++ }
                }
                $script:StatusBanner = [pscustomobject]@{
                    Text = "Pause/Resume: $okCount succeeded, $failCount failed."
                    Kind = if ($failCount -gt 0) { 'Warn' } else { 'Ok' }
                }
                Refresh-DashboardData
            }
        }
        'CONNECT'     {
            if ($targets.Count -ge 1) { Invoke-PowerActionOnTargets -Targets @($targets[0]) -Action 'Connect' }
            else {
                $script:StatusBanner = [pscustomobject]@{ Text = 'No VM selected to connect to.'; Kind = 'Warn' }
                Add-ActivityEntry -Level 'WARN' -Message 'No VM selected to connect to.'
            }
        }
        'INSPECT'     {
            if ($targets.Count -ge 1) { Invoke-InspectVmFlow -Vm $targets[0] }
            else {
                $script:StatusBanner = [pscustomobject]@{ Text = 'No VM selected to inspect.'; Kind = 'Warn' }
                Add-ActivityEntry -Level 'WARN' -Message 'No VM selected to inspect.'
            }
        }
        'GEN_START'    { Invoke-GenericStartFlow }
        'GEN_STOP'     { Invoke-GenericStopFlow }
        'PARSEC_LOGIN' {
            $res = Invoke-TriggerParsecLogin
            Set-StatusFromResult $res
        }
        'GEN_CREATE'   { Invoke-GenericCreateFlow }
        'GEN_DISKS'   { Invoke-GenericDisksFlow }
        'GEN_WIFI'    { Invoke-GenericWifiFlow }
        'NEW'         { Invoke-CreateSingleVmFlow }
        'BATCH'       { Invoke-CreateBatchVmFlow }
        'DELETE'      { Invoke-DeleteTargetsFlow -Targets $targets }
        'RELINK'      { Invoke-RelinkOrphansFlow }
        'GPUP'        { Invoke-GpuPFlow -Targets $targets }
        'STARTALL'    { Invoke-PowerActionOnTargets -Targets $managedVms -Action 'Start' }
        'STOPALL'     { Invoke-PowerActionOnTargets -Targets $managedVms -Action 'ShutDown' -RequireConfirm }
        'KILLALL'     { Invoke-PowerActionOnTargets -Targets $managedVms -Action 'TurnOff' -RequireConfirm }
        'TOGGLEALL'   {
            if ($script:VmList.Count -eq 0) {
                $script:StatusBanner = [pscustomobject]@{ Text = 'No VMs available to select.'; Kind = 'Info' }
            } elseif ($script:SelectedIds.Count -lt $script:VmList.Count) {
                foreach ($v in $script:VmList) { [void]$script:SelectedIds.Add($v.Id) }
                $script:StatusBanner = [pscustomobject]@{ Text = "Selected all $($script:VmList.Count) VM(s)."; Kind = 'Info' }
            } else {
                $script:SelectedIds.Clear()
                $script:StatusBanner = [pscustomobject]@{ Text = 'Cleared VM selection.'; Kind = 'Info' }
            }
        }
        'REFRESH'     { Refresh-DashboardData -ShowOverlay -LogSuccess }
        'NVIDIA'      { Invoke-StageNvidiaDriverFlow }
        'REFRESHTPL'  { Invoke-RefreshTemplateFlow }
        'WIFISTATUS'  { Invoke-WifiStatusFlow }
        'WIFIOPT'     { Invoke-WifiParsecFlow -Mode 'Optimize' }
        'WIFIRST'     { Invoke-WifiParsecFlow -Mode 'Reset' }
        'LOG'         { Show-TuiTextViewer -Title 'Session Activity Log' -Lines $(if ($script:ActivityLog.Count -gt 0) { $script:ActivityLog.ToArray() } else { @('No activity recorded yet.') }) }
        'QUIT'        { return $false }
    }
    return $true
}

$script:ExitReason        = 'Quit'
$script:SavedProgressPref = $global:ProgressPreference

try {
    $global:ProgressPreference = 'SilentlyContinue'
    Enter-TuiScreen
    Set-TuiBackgroundRenderer { Render-MainDashboard }
    Render-MainDashboard
    Invoke-StartupTasksParallel

    $running  = $true
    $needDraw = $true
    $script:LastLivePoll = [DateTime]::UtcNow
    while ($running) {
        if ($needDraw) {
            Render-MainDashboard
            $needDraw = $false
        }
        $ev = Read-TuiEvent -TimeoutMs 110

        if ($ev.Type -eq 'Tick') {
            $now = [DateTime]::UtcNow
            # Advance left-to-right letter shimmer wave whenever any VM is Running
            $hasActiveAnim = @($script:VmList | Where-Object { $_.State -eq 'Running' }).Count -gt 0
            if ($hasActiveAnim) {
                $script:AnimFrame = ($script:AnimFrame + 1) % 1000
                $needDraw = $true
            }
            # Lightweight live poll every 1.5s for uptime, CPU%, RAM, State, IP, KVP setup status, and host free RAM
            if (($now - $script:LastLivePoll).TotalMilliseconds -ge 1500) {
                $script:LastLivePoll = $now
                if ($script:HostSummary -and $script:HostSummary.IsAdmin) {
                    $poll = Update-VmLiveStats -CurrentVms $script:VmList -HostSummary $script:HostSummary -NewlyCreatedIds $script:NewlyCreatedVmIds
                    foreach ($done in @($poll.SetupCompleted)) {
                        $hNote = if ($done.GuestHostName) { " (hostname: $($done.GuestHostName))" } else { '' }
                        $msg = "'$($done.Name)' finished first-boot setup$hNote."
                        $script:StatusBanner = [pscustomobject]@{ Text = $msg; Kind = 'Ok' }
                        Add-ActivityEntry -Level 'OK' -Message $msg
                    }
                    foreach ($pName in @($poll.ParsecEntered)) {
                        $msg = "'$pName' waiting for Parsec approval — approve email then press [3] Parsec Login."
                        $script:StatusBanner = [pscustomobject]@{ Text = $msg; Kind = 'Warn' }
                        Add-ActivityEntry -Level 'WARN' -Message $msg
                    }
                    foreach ($pName in @($poll.ParsecCleared)) {
                        $msg = "'$pName' Parsec login complete."
                        $script:StatusBanner = [pscustomobject]@{ Text = $msg; Kind = 'Ok' }
                        Add-ActivityEntry -Level 'OK' -Message $msg
                    }
                    if ($poll.NeedsFullRefresh) {
                        Refresh-DashboardData
                        $needDraw = $true
                    } elseif ($poll.Changed) {
                        $needDraw = $true
                    }
                }
            }
            continue
        }

        if ($ev.Type -eq 'Resize') { $needDraw = $true; continue }

        $lay = $script:UiLayout
        $isTooSmall = ($null -ne $lay -and $lay.VmBoxTopY -lt 0)

        if ($ev.Type -eq 'Mouse') {
            if ($isTooSmall) { continue }
            if ($ev.MouseAction -eq 'Move') {
                $newHoverVm  = -1
                $newHoverAct = -1
                if ($null -ne $lay) {
                    if ($lay.RowToVmIdx.ContainsKey($ev.Y) -and $ev.X -lt $lay.LeftW) {
                        $newHoverVm = $lay.RowToVmIdx[$ev.Y]
                    } elseif ($ev.Y -ge $lay.ActBoxTopY -and $ev.Y -le $lay.ActBoxBottomY -and $ev.X -lt $lay.LeftW) {
                        foreach ($hb in $lay.ActionHitboxes) {
                            if ($ev.Y -eq $hb.Y -and $ev.X -ge $hb.X1 -and $ev.X -le $hb.X2) {
                                if (-not $hb.Disabled) { $newHoverAct = $hb.Index }
                                break
                            }
                        }
                    }
                }
                if ($newHoverVm -ne $script:HoverVmIdx -or $newHoverAct -ne $script:HoverActionIdx) {
                    $script:HoverVmIdx     = $newHoverVm
                    $script:HoverActionIdx = $newHoverAct
                    $needDraw = $true
                }
                continue
            }

            $needDraw = $true
            # Mouse wheel scrolls whichever pane the pointer is over
            if ($ev.MouseAction -eq 'WheelUp') {
                if ($lay -and $ev.X -ge $lay.LeftW) {
                    $script:LogAutoFollow = $false
                    $script:LogScroll = [math]::Max(0, $script:LogScroll - 3)
                } elseif ($lay -and $ev.Y -ge $lay.ActBoxTopY -and $ev.Y -le $lay.ActBoxBottomY) {
                    $script:ActionCursor = Move-ActionGridCursor -Current $script:ActionCursor -Direction 'UpArrow' -Cols $lay.ActCols -SelCount $lay.SelActCount -GenCount $lay.GenActCount
                } elseif ($script:VmList.Count -gt 0) {
                    $script:Cursor = ($script:Cursor - 1 + $script:VmList.Count) % $script:VmList.Count
                }
                continue
            }
            if ($ev.MouseAction -eq 'WheelDown') {
                if ($lay -and $ev.X -ge $lay.LeftW) {
                    $script:LogScroll = [math]::Min($lay.MaxLogScroll, $script:LogScroll + 3)
                    if ($script:LogScroll -ge $lay.MaxLogScroll) { $script:LogAutoFollow = $true }
                } elseif ($lay -and $ev.Y -ge $lay.ActBoxTopY -and $ev.Y -le $lay.ActBoxBottomY) {
                    $script:ActionCursor = Move-ActionGridCursor -Current $script:ActionCursor -Direction 'DownArrow' -Cols $lay.ActCols -SelCount $lay.SelActCount -GenCount $lay.GenActCount
                } elseif ($script:VmList.Count -gt 0) {
                    $script:Cursor = ($script:Cursor + 1) % $script:VmList.Count
                }
                continue
            }

            if ($null -ne $lay) {
                # Click inside Right Log Pane
                if ($ev.X -ge $lay.LeftW) {
                    $script:ActivePane = 'Log'
                    if ($ev.MouseAction -eq 'DoubleClick') {
                        $script:HoverVmIdx = -1; $script:HoverActionIdx = -1
                        $running = Invoke-DashboardAction 'LOG'
                    }
                    continue
                }

                # Click inside Actions Grid
                if ($ev.Y -ge $lay.ActBoxTopY -and $ev.Y -le $lay.ActBoxBottomY) {
                    $script:ActivePane = 'Actions'
                    if ($ev.MouseAction -in @('Click','DoubleClick')) {
                        foreach ($hb in $lay.ActionHitboxes) {
                            if ($ev.Y -eq $hb.Y -and $ev.X -ge $hb.X1 -and $ev.X -le $hb.X2) {
                                $script:ActionCursor = $hb.Index
                                if (-not $hb.Disabled) {
                                    $script:HoverVmIdx = -1; $script:HoverActionIdx = -1
                                    $running = Invoke-DashboardAction $hb.Code
                                } else {
                                    $msg = 'Action unavailable for current selection (select a single VM first).'
                                    $script:StatusBanner = [pscustomobject]@{ Text = $msg; Kind = 'Warn' }
                                    Add-ActivityEntry -Level 'WARN' -Message $msg
                                }
                                break
                            }
                        }
                    }
                    continue
                }

                # Click / DoubleClick / RightClick inside VM Table
                if ($lay.RowToVmIdx.ContainsKey($ev.Y)) {
                    $script:ActivePane = 'VMs'
                    $idx = $lay.RowToVmIdx[$ev.Y]
                    $script:Cursor = $idx
                    if ($ev.MouseAction -eq 'Click' -and $ev.X -ge $lay.CheckboxX1 -and $ev.X -le $lay.CheckboxX2) {
                        $id = $script:VmList[$idx].Id
                        if ($script:SelectedIds.Contains($id)) { [void]$script:SelectedIds.Remove($id) }
                        else { [void]$script:SelectedIds.Add($id) }
                    } elseif ($ev.MouseAction -in @('DoubleClick','RightClick')) {
                        $script:HoverVmIdx = -1; $script:HoverActionIdx = -1
                        Show-VmContextPopup
                    }
                    continue
                }
            }
            continue
        }

        # Ignore modified Ctrl/Alt key combos (Ctrl+C is already handled in Read-TuiEvent)
        if (($ev.Modifiers -band ([ConsoleModifiers]::Control -bor [ConsoleModifiers]::Alt)) -ne 0) {
            continue
        }

        # While terminal is too small (< 64x18), block all actions/navigation except Quit
        if ($isTooSmall) {
            if ($ev.Key -eq 'Q') { $running = $false }
            continue
        }

        $needDraw = $true
        $script:HoverVmIdx = -1; $script:HoverActionIdx = -1

        # Keyboard handling
        if ($ev.Key -eq 'Tab') {
            $script:ActivePane = switch ($script:ActivePane) {
                'VMs'     { 'Actions' }
                'Actions' { 'Log' }
                default   { 'VMs' }
            }
            continue
        }

        # Pane-specific directional navigation
        if ($script:ActivePane -eq 'Actions' -and $ev.Key -in @('UpArrow','DownArrow','LeftArrow','RightArrow','Enter','Spacebar')) {
            $cols   = if ($lay) { $lay.ActCols }     else { 4 }
            $selCnt = if ($lay) { $lay.SelActCount } else { 10 }
            $genCnt = if ($lay) { $lay.GenActCount } else { 9 }
            switch ($ev.Key) {
                'LeftArrow'  { $script:ActionCursor = Move-ActionGridCursor -Current $script:ActionCursor -Direction 'LeftArrow'  -Cols $cols -SelCount $selCnt -GenCount $genCnt }
                'RightArrow' { $script:ActionCursor = Move-ActionGridCursor -Current $script:ActionCursor -Direction 'RightArrow' -Cols $cols -SelCount $selCnt -GenCount $genCnt }
                'UpArrow'    { $script:ActionCursor = Move-ActionGridCursor -Current $script:ActionCursor -Direction 'UpArrow'    -Cols $cols -SelCount $selCnt -GenCount $genCnt }
                'DownArrow'  { $script:ActionCursor = Move-ActionGridCursor -Current $script:ActionCursor -Direction 'DownArrow'  -Cols $cols -SelCount $selCnt -GenCount $genCnt }
                default {
                    $cat = @(Get-DashboardActionCatalog)
                    if ($script:ActionCursor -ge 0 -and $script:ActionCursor -lt $cat.Count) {
                        $selAct = $cat[$script:ActionCursor]
                        if (-not $selAct.Disabled) {
                            $running = Invoke-DashboardAction $selAct.Code
                        } else {
                            $script:StatusBanner = [pscustomobject]@{ Text = 'Action unavailable for current selection.'; Kind = 'Warn' }
                        }
                    }
                }
            }
            continue
        }

        if ($script:ActivePane -eq 'Log' -and $ev.Key -in @('UpArrow','DownArrow','PageUp','PageDown','Home','End','Enter')) {
            $maxS = if ($lay) { $lay.MaxLogScroll } else { 0 }
            switch ($ev.Key) {
                'UpArrow'   { $script:LogAutoFollow = $false; $script:LogScroll = [math]::Max(0, $script:LogScroll - 1) }
                'DownArrow' { $script:LogScroll = [math]::Min($maxS, $script:LogScroll + 1); if ($script:LogScroll -ge $maxS) { $script:LogAutoFollow = $true } }
                'PageUp'    { $script:LogAutoFollow = $false; $script:LogScroll = [math]::Max(0, $script:LogScroll - 8) }
                'PageDown'  { $script:LogScroll = [math]::Min($maxS, $script:LogScroll + 8); if ($script:LogScroll -ge $maxS) { $script:LogAutoFollow = $true } }
                'Home'      { $script:LogAutoFollow = $false; $script:LogScroll = 0 }
                'End'       { $script:LogAutoFollow = $true; $script:LogScroll = $maxS }
                'Enter'     { $running = Invoke-DashboardAction 'LOG' }
            }
            continue
        }

        # Global hotkeys & VM List navigation
        switch ($ev.Key) {
            'UpArrow' {
                if ($script:VmList.Count -gt 0) {
                    $script:Cursor = ($script:Cursor - 1 + $script:VmList.Count) % $script:VmList.Count
                }
            }
            'DownArrow' {
                if ($script:VmList.Count -gt 0) {
                    $script:Cursor = ($script:Cursor + 1) % $script:VmList.Count
                }
            }
            'Home' { $script:Cursor = 0 }
            'End'  { if ($script:VmList.Count -gt 0) { $script:Cursor = $script:VmList.Count - 1 } }
            'Spacebar' {
                if ($script:VmList.Count -gt 0) {
                    $id = $script:VmList[$script:Cursor].Id
                    if ($script:SelectedIds.Contains($id)) { [void]$script:SelectedIds.Remove($id) }
                    else { [void]$script:SelectedIds.Add($id) }
                }
            }
            'Enter'  { Show-VmContextPopup }
            'S'      { $running = Invoke-DashboardAction 'START' }
            'X'      { $running = Invoke-DashboardAction 'SHUTDOWN' }
            'K'      { $running = Invoke-DashboardAction 'TURNOFF' }
            'T'      { $running = Invoke-DashboardAction 'RESTART' }
            'P'      { $running = Invoke-DashboardAction 'PAUSERESUME' }
            'V'      { $running = Invoke-DashboardAction 'SAVE' }
            'C'      { $running = Invoke-DashboardAction 'CONNECT' }
            'I'      { $running = Invoke-DashboardAction 'INSPECT' }
            'N'      { $running = Invoke-DashboardAction 'GEN_CREATE' }
            'B'      { $running = Invoke-DashboardAction 'BATCH' }
            'D'      { $running = Invoke-DashboardAction 'DELETE' }
            'Delete' { $running = Invoke-DashboardAction 'DELETE' }
            'O'      { $running = Invoke-DashboardAction 'GEN_DISKS' }
            'G'      { $running = Invoke-DashboardAction 'GPUP' }
            'D1'     { $running = Invoke-DashboardAction 'GEN_START' }
            'D2'     { $running = Invoke-DashboardAction 'GEN_STOP' }
            'D3'     { $running = Invoke-DashboardAction 'PARSEC_LOGIN' }
            'A'      { $running = Invoke-DashboardAction 'TOGGLEALL' }
            'R'      { $running = Invoke-DashboardAction 'REFRESH' }
            'F5'     { $running = Invoke-DashboardAction 'REFRESH' }
            'U'      { $running = Invoke-DashboardAction 'NVIDIA' }
            'F'      { $running = Invoke-DashboardAction 'REFRESHTPL' }
            'W'      { $running = Invoke-DashboardAction 'GEN_WIFI' }
            'E'      { $running = Invoke-DashboardAction 'WIFIRST' }
            'L'      { $running = Invoke-DashboardAction 'LOG' }
            'Q'      { $running = $false }
            'Escape' {
                if ($script:SelectedIds.Count -gt 0) {
                    $script:SelectedIds.Clear()
                } else {
                    $running = $false
                }
            }
            default {
                if ($ev.KeyChar -eq '?') { $running = Invoke-DashboardAction 'WIFISTATUS' }
            }
        }
    }
} catch [System.OperationCanceledException] {
    $script:ExitReason = 'Ctrl+C'
} catch {
    $script:ExitReason = 'Error'
    Invoke-AutoWifiShutdown -Reason 'Error Cleanup'
    Exit-TuiScreen
    Write-Host "`n[VM-Manager Error] $($_.Exception.Message)" -ForegroundColor Red
    Write-Host $_.ScriptStackTrace -ForegroundColor DarkGray
    Write-Host "`nPress any key to exit..." -ForegroundColor Yellow
    try { [void][Console]::ReadKey($true) } catch { Read-Host }
} finally {
    Invoke-AutoWifiShutdown -Reason $script:ExitReason
    $global:ProgressPreference = $script:SavedProgressPref
    Exit-TuiScreen
}

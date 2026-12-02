#Requires -Version 5.1
<#
.SYNOPSIS
    Idempotent host SMB share setup for Hyper-V guest VMs (configured via config.json).
.DESCRIPTION
    Creates folders (if missing), configures NTFS ACLs, and creates/updates the SMB share(s)
    configured in config.json (VMChannel by default, plus any AdditionalShares). Safe to re-run anytime.
.EXAMPLE
    .\Setup-SmbShares.ps1
.EXAMPLE
    .\Setup-SmbShares.ps1 -VerifyOnly
.EXAMPLE
    .\Setup-SmbShares.ps1 -Recreate
#>
[CmdletBinding()]
param(
    [switch]$VerifyOnly,
    [switch]$Recreate,
    [switch]$NoElevate
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator
)
if (-not $VerifyOnly -and -not $isAdmin) {
    if (-not $NoElevate) {
        $exe = (Get-Process -Id $PID).Path
        $argList = @('-NoExit', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$PSCommandPath`"")
        if ($Recreate) { $argList += '-Recreate' }
        Start-Process -FilePath $exe -ArgumentList $argList -Verb RunAs
        exit 0
    }
    throw 'Administrator privileges are required to create or modify SMB shares.'
}

function Ensure-VmSmbShare {
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][ValidateSet('ReadOnly', 'ReadWrite')][string]$Access,
        [string]$Description = ''
    )

    $guestAccounts = @('Everyone', "$env:COMPUTERNAME\Guest")
    $normWanted    = $Path.TrimEnd('\')

    if ($VerifyOnly) {
        $existing = Get-SmbShare -Name $Name -ErrorAction SilentlyContinue
        if (-not $existing) {
            Write-Host "[MISSING] Share '\\$env:COMPUTERNAME\$Name' (expected: $Path)" -ForegroundColor Yellow
            return
        }
        $normExisting = ([string]$existing.Path).TrimEnd('\')
        if ($normExisting -ine $normWanted) {
            Write-Host "[MISMATCH] Share '\\$env:COMPUTERNAME\$Name' -> $($existing.Path) (expected: $Path)" -ForegroundColor Yellow
        } elseif (-not (Test-Path -LiteralPath $existing.Path)) {
            Write-Host "[MISSING DIR] Share '\\$env:COMPUTERNAME\$Name' -> $($existing.Path) does not exist on disk" -ForegroundColor Red
        } else {
            Write-Host "[OK] Share '\\$env:COMPUTERNAME\$Name' -> $($existing.Path)" -ForegroundColor Green
        }
        Get-SmbShareAccess -Name $Name | Format-Table AccountName, AccessRight, AccessControlType -AutoSize
        return
    }

    # 1. Inspect existing share BEFORE mutating disk/ACLs
    $existing = Get-SmbShare -Name $Name -ErrorAction SilentlyContinue
    if ($existing) {
        $normExisting = ([string]$existing.Path).TrimEnd('\')
        if ($Recreate) {
            Remove-SmbShare -Name $Name -Force
            $existing = $null
        } elseif ($normExisting -ine $normWanted) {
            Write-Warning "Share '$Name' already points to '$($existing.Path)' (expected '$Path'). Re-run with -Recreate to repoint."
            return
        }
    }

    # 2. Ensure directory exists
    if (-not (Test-Path -LiteralPath $Path)) {
        New-Item -Path $Path -ItemType Directory -Force | Out-Null
    }

    # 3. Converge NTFS permissions for Everyone and local Guest account
    $rights  = if ($Access -eq 'ReadWrite') {
        [System.Security.AccessControl.FileSystemRights]::Modify
    } else {
        [System.Security.AccessControl.FileSystemRights]::ReadAndExecute
    }
    $inherit = [System.Security.AccessControl.InheritanceFlags]::ContainerInherit -bor [System.Security.AccessControl.InheritanceFlags]::ObjectInherit
    $prop    = [System.Security.AccessControl.PropagationFlags]::None
    $allow   = [System.Security.AccessControl.AccessControlType]::Allow

    $acl = Get-Acl -LiteralPath $Path
    foreach ($acct in $guestAccounts) {
        $rule = New-Object System.Security.AccessControl.FileSystemAccessRule($acct, $rights, $inherit, $prop, $allow)
        $acl.SetAccessRule($rule)
    }
    Set-Acl -LiteralPath $Path -AclObject $acl

    # 4. Create or converge SMB share & permissions
    $smbRight = if ($Access -eq 'ReadWrite') { 'Change' } else { 'Read' }
    if (-not $existing) {
        $params = @{
            Name       = $Name
            Path       = $Path
            FullAccess = 'BUILTIN\Administrators'
        }
        if ($Access -eq 'ReadWrite') { $params['ChangeAccess'] = $guestAccounts }
        else                         { $params['ReadAccess']   = $guestAccounts }
        if ($Description)            { $params['Description']  = $Description }

        New-SmbShare @params | Out-Null
        Write-Host "[CREATED] \\$env:COMPUTERNAME\$Name -> $Path ($Access)" -ForegroundColor Green
    } else {
        $curAccess = @(Get-SmbShareAccess -Name $Name -ErrorAction SilentlyContinue)
        Grant-SmbShareAccess -Name $Name -AccountName 'BUILTIN\Administrators' -AccessRight Full -Force | Out-Null
        foreach ($acct in $guestAccounts) {
            $curEntry = $curAccess | Where-Object { $_.AccountName -ieq $acct } | Select-Object -First 1
            if ($curEntry -and $curEntry.AccessRight.ToString() -ine $smbRight) {
                Revoke-SmbShareAccess -Name $Name -AccountName $acct -Force | Out-Null
            }
            Grant-SmbShareAccess -Name $Name -AccountName $acct -AccessRight $smbRight -Force | Out-Null
        }
        if ([string]$existing.Description -ne $Description) {
            Set-SmbShare -Name $Name -Description $Description -Force | Out-Null
        }
        Write-Host "[UPDATED] \\$env:COMPUTERNAME\$Name -> $Path ($Access)" -ForegroundColor Cyan
    }
}

# --- Load configured SMB shares from config.json (defaults to VMChannel only) ---
$configPath  = Join-Path $PSScriptRoot 'config.json'
$channelName = 'VMChannel'
$channelDir  = Join-Path $PSScriptRoot 'VMChannel'
$extraShares = @()

if (Test-Path -LiteralPath $configPath) {
    try {
        $cfg = Get-Content -LiteralPath $configPath -Raw -Encoding UTF8 | ConvertFrom-Json -ErrorAction Stop
        if ($cfg.PSObject.Properties.Name -contains 'ChannelShareName' -and -not [string]::IsNullOrWhiteSpace([string]$cfg.ChannelShareName)) {
            $channelName = [string]$cfg.ChannelShareName
        }
        if ($cfg.PSObject.Properties.Name -contains 'ChannelDir' -and -not [string]::IsNullOrWhiteSpace([string]$cfg.ChannelDir)) {
            $rawDir = [string]$cfg.ChannelDir
            $channelDir = if ([System.IO.Path]::IsPathRooted($rawDir)) { $rawDir } else { Join-Path $PSScriptRoot $rawDir }
        }
        if ($cfg.PSObject.Properties.Name -contains 'AdditionalShares' -and $null -ne $cfg.AdditionalShares) {
            $extraShares = @($cfg.AdditionalShares)
        }
    } catch {
        Write-Warning "Failed to parse '$configPath': $($_.Exception.Message). Using default VMChannel share only."
    }
}

$shareDefs = New-Object System.Collections.Generic.List[object]
$shareDefs.Add([pscustomobject]@{
    Name        = $channelName
    Path        = $channelDir
    Access      = 'ReadWrite'
    Description = 'HyperV-MultiVM host-guest channel'
})

foreach ($sh in $extraShares) {
    if (-not $sh.Name -or -not $sh.Path) { continue }
    $resolvedPath = if ([System.IO.Path]::IsPathRooted([string]$sh.Path)) { [string]$sh.Path } else { Join-Path $PSScriptRoot ([string]$sh.Path) }
    $access = if ($sh.PSObject.Properties.Name -contains 'Access' -and ([string]$sh.Access -in @('ReadOnly', 'ReadWrite'))) { [string]$sh.Access } else { 'ReadOnly' }
    $desc   = if ($sh.PSObject.Properties.Name -contains 'Description' -and $sh.Description) { [string]$sh.Description } else { 'Shared host folder' }
    $shareDefs.Add([pscustomobject]@{
        Name        = [string]$sh.Name
        Path        = $resolvedPath
        Access      = $access
        Description = $desc
    })
}

foreach ($sd in $shareDefs) {
    Ensure-VmSmbShare -Name $sd.Name -Path $sd.Path -Access $sd.Access -Description $sd.Description
}

if (-not $VerifyOnly) {
    Write-Host "`nActive VM SMB Shares:" -ForegroundColor White
    $shareNames = @($shareDefs | ForEach-Object { $_.Name })
    Get-SmbShare -Name $shareNames -ErrorAction SilentlyContinue |
        Format-Table Name, Path, Description -AutoSize
}

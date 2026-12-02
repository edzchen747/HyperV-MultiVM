# MultiVMSetup (Guest Automation)

Automated Windows guest boot scripts for **HyperV-MultiVM** cloned VMs. See the root [README.md](../../README.md) for full host + guest documentation.

## What Runs on Boot
1. **Boot 1 (first boot of a fresh clone):** Clears any cloned Parsec session (`user.bin`), renames the VM to `<BaseName>-<LastMACByteHex>`, and reboots.
2. **Boot 2+ (every logon):**
   - `bootstrap.ps1` syncs the latest scripts and `guest-config.json` from `\\<HostName>\<ChannelShareName>\MultiVMSetup` into `Documents\MultiVMSetup-temp`.
   - `Map-SmbShares.ps1` maps `VMChannel` and any configured `MappedShares`.
   - `Sync-HostSteamClient.ps1` & `Register-SteamHostLibrary.ps1` (if enabled and host Steam share is reachable) symlink the host Steam client and read-only `steamapps` library into a local writable shadow library (`C:\SteamHostLibrary`).
   - `parsec.ahk` (if enabled, skipped on the Origin VM) signs into Parsec using `\\<HostName>\<ChannelShareName>\.env` (supporting optional per-VM overrides `PARSEC_EMAIL_<VMNAME>` / `PARSEC_PASSWORD_<VMNAME>`) and watches `parsec_login.trigger` for host-triggered retries.

## Base VM Setup (One Command)
Inside your Origin Windows VM, run:
```powershell
powershell -ExecutionPolicy Bypass -File "\\YOUR-HOST-PC\VMChannel\MultiVMSetup\Setup-OriginVM.ps1"
```
This automatically copies `MultiVMSetup` to `Documents\MultiVMSetup`, registers the `MultiVM Bootstrap` scheduled task, installs Parsec and AutoHotkey v2 via `winget`, maps configured guest SMB shares, renames the Origin VM to `<BaseName>-99`, and prompts to shut down.

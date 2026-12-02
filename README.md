# HyperV-MultiVM

A zero-dependency PowerShell 7 interactive Terminal UI (TUI) and guest automation suite for running multiple **GPU-Partitioned (GPU-P) Windows Hyper-V VMs** from a single master image. VMs are **highly configurable** out of the box — automatically installing **Steam** and **Parsec**, auto-signing into **Parsec** on boot, sharing your host Steam library with zero game duplication, and scaling via parallel provisioning, differencing-disk rebuilds, and automated NVIDIA guest driver staging.

![HyperV-MultiVM TUI](docs/tui-screenshot.png)

---

## Features

### Highly Configurable Guest Automation (`VMChannel/MultiVMSetup/`)
- **Automated Parsec Install & Auto-Login**: `Setup-OriginVM.ps1` auto-installs **Parsec** and **AutoHotkey v2** via `winget`, and every clone automatically signs into Parsec using `VMChannel\.env` (with optional per-VM credential overrides) and watches `parsec_login.trigger` for instant retries after email approval.
- **Automated Steam Install & Zero-Duplication Library Sharing**: Syncs static host Steam client binaries via symlinks (with automatic `winget` install fallback) and mounts your read-only host game library (`steamapps\common`, `workshop`) through a local writable shadow library (`C:\SteamHostLibrary`), saving tens of GBs per VM.
- **Self-Updating via SMB**: `bootstrap.ps1` mirrors `\\<Host>\VMChannel\MultiVMSetup` on every logon — customize or add your own guest setup steps once on the host without rebuilding VMs.
- **Automatic Clone Identity**: Renames fresh clones to `<BaseName>-<LastMACByteHex>` on first boot, maps configured guest SMB shares, tunes Windows visual effects for performance, and clears cloned Parsec sessions (`user.bin`).

### Host TUI (`VM-Manager.ps1`)
- **Zero-dependency PowerShell 7 TUI** with mouse click/hover/wheel + keyboard navigation and floating popups.
- **Parallel Provisioning & Batch Actions**: Create, start, stop, kill, pause/resume, relink, GPU-P toggle, or delete multiple VMs concurrently.
- **Differencing Disk Workflow**: Provision lightweight clones from a single `<BaseName>Template.vhdx` copied from `<BaseName>Origin.vhdx`. Rebuild all VMs from an updated Origin image in one click (`[F] Refresh Template`).
- **GPU-P & NVIDIA Driver Staging**: Configure Hyper-V GPU-P adapters (`LowMmio` / `HighMmio`) and automatically stage the latest host NVIDIA driver into your Origin or offline VM VHDX.
- **Live Parsec Alerting**: Polls `VMChannel\*.waiting` and flashes a red `⚠ Parsec` indicator when a VM needs email IP approval; trigger retries across waiting VMs directly from the TUI (`[L] Parsec Login`).
- **Instant Host Wi-Fi Tuning**: Automatically optimizes host Wi-Fi adapter settings for low-latency Parsec streaming on launch and restores defaults on exit.

---

## Security & Trust Model

> [!IMPORTANT]
> **HyperV-MultiVM is designed for solo multi-boxing, households, LAN parties, and close trusted friends — not for hosting untrusted public users.**

- **VM Admin Boundary**: The host administrator controls all VM disks, and `VMChannel` is shared across guest VMs.
- **Steam Sessions**: Friends signing into their own Steam accounts inside a VM should **uncheck "Remember me"** or sign out when done. Running `[F] Refresh Template` wipes all differencing disks cleanly.
- **Parsec Account Modes** (choose the tradeoff that fits your group):

| Mode | Accounts Needed | Native Parsec Mic Passthrough | Cross-Friend Risk | Setup |
|---|---|---|---|---|
| **Single Account** *(default)* | 1 total | Yes | High if a friend forgets to disable Hosting on their own PC | Set `PARSEC_EMAIL` / `PARSEC_PASSWORD` in `VMChannel\.env`. **Remind every connecting user to turn OFF Hosting in Parsec on their own PC.** |
| **Per-VM / Per-Slot Accounts** | 1 per concurrent slot *(tip: Gmail `you+vm1@gmail.com` aliases route to 1 inbox)* | Yes | None | Add `PARSEC_EMAIL_<VMNAME>` / `PARSEC_PASSWORD_<VMNAME>` entries in `VMChannel\.env`. |
| **Host Account + Friends Auto-Approve** | 1 host account (friends use their own) | No *(use Discord on client PC)* | None | Keep `VMChannel\.env` private to the host; add friends in Parsec and enable **"Can connect without your approval"**. |

---

## Prerequisites

- **Windows 10/11 Pro, Enterprise, or Education** (Hyper-V required)
- **PowerShell 7+** (`winget install --id Microsoft.PowerShell --source winget`)
- **Hyper-V enabled**:
  ```powershell
  Enable-WindowsOptionalFeature -Online -FeatureName Microsoft-Hyper-V -All
  ```
- **GPU supporting Hyper-V GPU-P** (most modern NVIDIA/AMD/Intel WDDM 2.5+ GPUs)

---

## Quick Start

### 1. Clone & Run the Setup Wizard
```powershell
git clone https://github.com/edzchen747/HyperV-MultiVM.git
cd HyperV-MultiVM
.\Setup.ps1
```

`Setup.ps1` will:
1. Verify PowerShell 7, Hyper-V, and host hardware (CPU, RAM, GPU).
2. Auto-calculate recommended per-VM resource limits for your hardware and let you customize them.
3. Generate your local (gitignored) `config.json`, `VMChannel\guest-config.json`, and `VMChannel\.env`.
4. Help you source a Windows 11 ISO or create your `<BaseName>Origin` VM.
5. Configure the host `VMChannel` SMB share and NTFS ACLs via `Setup-SmbShares.ps1`.
6. Optionally create an elevated Start Menu shortcut (`HyperV-MultiVM`).

### 2. Source a Windows Image & Prepare the Origin VM
You can use **any Windows 11 ISO** you prefer:
- **Official Microsoft Windows 11 ISO**: [microsoft.com/software-download/windows11](https://www.microsoft.com/software-download/windows11)
- **Latest Cumulative Builds (UUP dump)**: [uupdump.net](https://uupdump.net/)
- **Custom / Debloated ISO**: Build your own (e.g., via official ISO + Tiny11Builder or Chris Titus WinUtil) and point `Setup.ps1` to your `.iso` or pre-built `.vhdx`.

Inside your `<BaseName>Origin` VM (after installing Windows), run **one command**:
```powershell
powershell -ExecutionPolicy Bypass -File "\\YOUR-HOST-PC\VMChannel\MultiVMSetup\Setup-OriginVM.ps1"
```
`Setup-OriginVM.ps1` automatically copies `MultiVMSetup` locally, registers the `MultiVM Bootstrap` logon task, installs **Parsec** and **AutoHotkey v2** via `winget`, maps any configured guest SMB shares, renames the Origin VM to `<BaseName>-99`, and offers to shut it down cleanly.

### 3. Launch the TUI
Run `.\Launch-VM-Manager.cmd` (or `pwsh -File .\VM-Manager.ps1` — auto-elevates via UAC):
1. Press `[O]` → **Stage NVIDIA GPU Drivers into VHDX** to inject your host GPU driver into `<BaseName>Origin.vhdx`.
2. Press `[C]` → **Batch Create Multiple VMs** (auto-creates `<BaseName>Template.vhdx` from Origin, creates differencing disks, assigns unique MACs, attaches GPU-P, and boots your VMs in parallel).

---

## Sizing VM Resource Limits

`Setup.ps1` computes sensible defaults automatically, and you can adjust them anytime in `config.json` (or per-VM inside the Create modal). Here is how to calculate each parameter for your host:

| Parameter | Formula / Guideline | Why It Matters |
|---|---|---|
| **`DefaultCpuCount`** (vCPUs) | `floor((HostThreads - 2) / ConcurrentVMs)` (typically `4`–`8`) | Leave at least 2 logical threads for the host OS, Hyper-V hypervisor, and Parsec networking. |
| **`DefaultCpuMax`** (%) | `floor(85 / ConcurrentVMs)` (e.g., `40%` for 2 VMs, `20%` for 4 VMs) | Hard cap of total host CPU per VM so one heavy game/shader compile cannot freeze the host or other VMs. |
| **`DefaultCpuReserve`** (%) | `floor(40 / ConcurrentVMs)` (e.g., `20%` for 2 VMs, `10%` for 4 VMs) | Guaranteed minimum CPU share per VM under contention. Never let `Reserve × ConcurrentVMs` exceed `~60%`. |
| **`DefaultMemoryMB`** (RAM) | `floor((HostRamGB - 8) / ConcurrentVMs)` in MB (aligned to `512` MB) | Leave `~8 GB` for Windows host + GPU driver memory. With **Dynamic Memory** enabled, VMs start at `DefaultMemoryMB` and grow on demand. |
| **`DefaultResolutionX/Y`** | `1920×1080` (recommended default) | Lower resolution reduces GPU VRAM & video encoder load significantly when running 3+ concurrent streams. |
| **`LowMmioBytes` / `HighMmioBytes`** | `1 GB` / `32 GB` (defaults) | Required by Hyper-V GPU-P for mapping GPU BARs into the guest. Increase `HighMmioBytes` only if using >24 GB VRAM GPUs. |

### Example Host Profiles

| Host Hardware | Concurrent VMs | vCPUs | CPU Max | CPU Reserve | Startup RAM |
|---|---|---|---|---|---|
| 16 GB RAM / 12 threads | 2 VMs | 4 | 40% | 15% | 4096 MB |
| 32 GB RAM / 16 threads | 3 VMs | 4 | 25% | 10% | 6144 MB |
| 64 GB RAM / 24 threads | 4 VMs | 4 | 20% | 10% | 8192 MB |

---

## Configuration Reference

- **`config.example.json`** — Checked-in defaults. Copy or run `.\Setup.ps1` to generate your gitignored **`config.json`**.
- **`VMChannel/guest-config.example.json`** — Checked-in guest template. `Setup.ps1` writes your gitignored **`VMChannel/guest-config.json`** and syncs a copy into `VMChannel/MultiVMSetup/guest-config.json`.
- **`VMChannel/.env.example`** — Checked-in Parsec credentials template. Copy to **`VMChannel/.env`** (gitignored).

### Optional Additional SMB Shares (e.g., Shared Steam Library)
By default, only `VMChannel` is shared (no drive letters are ever mapped on the host). To share a read-only host folder (such as your Steam installation for zero-duplication game sharing), add entries to `AdditionalShares` in `config.json` (`DriveLetter` is mapped **inside guest VMs only**) and re-run `.\Setup-SmbShares.ps1`:

```json
"AdditionalShares": [
  {
    "Name": "SharedApps",
    "Path": "C:\\SharedApps",
    "Access": "ReadOnly",
    "DriveLetter": "Z:",
    "Description": "Shared host apps & Steam library"
  }
]
```

---

## TUI Controls

| Key | Action |
|---|---|
| `↑` / `↓` / Mouse Click | Navigate VMs, Actions, or Activity Log |
| `Space` / `A` / `X` | Toggle multi-select / Select all / Clear selection |
| `Tab` | Switch active pane (`VMs` → `Actions` → `Log`) |
| `S` / `P` / `K` / `G` | Start / Shut Down / Turn Off / Toggle GPU-P |
| `C` / `D` / `I` / `V` | Create VM(s) / Delete VM(s) / Inspect VM / Open VMConnect |
| `O` / `F` | Disks, Template & NVIDIA Drivers / Refresh Template & Rebuild VMs |
| `L` / `W` | Trigger Parsec Login / Host Wi-Fi Optimization |
| `R` / `Q` | Refresh Dashboard / Quit (auto-restores Wi-Fi defaults) |

---

## Verification & Troubleshooting

- **Verify SMB shares without UAC**: `.\Setup-SmbShares.ps1 -VerifyOnly`
- **Verify full setup**: `.\Setup.ps1 -VerifyOnly`
- **Guest boot logs**: Check `VMChannel\logs\<BaseName>-<MAC>.log` (falls back to `C:\ProgramData\MultiVMSetup\logs\` inside the VM if the share is unreachable).

---

## License

[MIT](LICENSE)

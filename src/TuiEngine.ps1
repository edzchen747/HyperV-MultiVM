#Requires -Version 7.0
<#
.SYNOPSIS
    Zero-dependency ANSI TUI rendering and interactive widget engine for PowerShell 7.
    Supports native Windows Console mouse events (clicks, double-click, right-click, wheel)
    and instant window resize re-rendering in both Windows Terminal and ConHost.
#>

Set-StrictMode -Version Latest

#region Native Win32 Console Input (Mouse + Keyboard + Instant Resize)

if (-not ('VmmTuiNative.ConsoleInput' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;

namespace VmmTuiNative
{
    public class InputEvent
    {
        public string Type;         // "Key" | "Mouse" | "Resize"
        public ConsoleKey Key;
        public char KeyChar;
        public ConsoleModifiers Modifiers;
        public string MouseAction;  // "Click" | "DoubleClick" | "RightClick" | "WheelUp" | "WheelDown"
        public int X;               // 0-based viewport column
        public int Y;               // 0-based viewport row
    }

    public static class ConsoleInput
    {
        private const int STD_INPUT_HANDLE  = -10;
        private const int STD_OUTPUT_HANDLE = -11;

        private const uint ENABLE_PROCESSED_INPUT        = 0x0001;
        private const uint ENABLE_WINDOW_INPUT           = 0x0008;
        private const uint ENABLE_MOUSE_INPUT            = 0x0010;
        private const uint ENABLE_QUICK_EDIT_MODE        = 0x0040;
        private const uint ENABLE_EXTENDED_FLAGS         = 0x0080;
        private const uint ENABLE_VIRTUAL_TERMINAL_OUT   = 0x0004;

        private const ushort KEY_EVENT                = 0x0001;
        private const ushort MOUSE_EVENT              = 0x0002;
        private const ushort WINDOW_BUFFER_SIZE_EVENT = 0x0004;

        private const uint MOUSE_MOVED    = 0x0001;
        private const uint DOUBLE_CLICK   = 0x0002;
        private const uint MOUSE_WHEELED  = 0x0004;

        private const uint RIGHT_ALT_PRESSED  = 0x0001;
        private const uint LEFT_ALT_PRESSED   = 0x0002;
        private const uint RIGHT_CTRL_PRESSED = 0x0004;
        private const uint LEFT_CTRL_PRESSED  = 0x0008;
        private const uint SHIFT_PRESSED      = 0x0010;

        [StructLayout(LayoutKind.Sequential)]
        private struct COORD { public short X; public short Y; }

        [StructLayout(LayoutKind.Sequential)]
        private struct SMALL_RECT { public short Left; public short Top; public short Right; public short Bottom; }

        [StructLayout(LayoutKind.Sequential)]
        private struct CONSOLE_SCREEN_BUFFER_INFO
        {
            public COORD dwSize;
            public COORD dwCursorPosition;
            public ushort wAttributes;
            public SMALL_RECT srWindow;
            public COORD dwMaximumWindowSize;
        }

        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        private struct KEY_EVENT_RECORD
        {
            public int bKeyDown;
            public ushort wRepeatCount;
            public ushort wVirtualKeyCode;
            public ushort wVirtualScanCode;
            public char UnicodeChar;
            public uint dwControlKeyState;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct MOUSE_EVENT_RECORD
        {
            public COORD dwMousePosition;
            public uint dwButtonState;
            public uint dwControlKeyState;
            public uint dwEventFlags;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct WINDOW_BUFFER_SIZE_RECORD { public COORD dwSize; }

        [StructLayout(LayoutKind.Explicit, CharSet = CharSet.Unicode)]
        private struct INPUT_RECORD
        {
            [FieldOffset(0)] public ushort EventType;
            [FieldOffset(4)] public KEY_EVENT_RECORD KeyEvent;
            [FieldOffset(4)] public MOUSE_EVENT_RECORD MouseEvent;
            [FieldOffset(4)] public WINDOW_BUFFER_SIZE_RECORD WindowBufferSizeEvent;
        }

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern IntPtr GetStdHandle(int nStdHandle);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool GetConsoleMode(IntPtr hConsoleHandle, out uint lpMode);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool SetConsoleMode(IntPtr hConsoleHandle, uint dwMode);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool GetConsoleScreenBufferInfo(IntPtr hConsoleOutput, out CONSOLE_SCREEN_BUFFER_INFO lpConsoleScreenBufferInfo);

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern bool ReadConsoleInputW(IntPtr hConsoleInput, [Out] INPUT_RECORD[] lpBuffer, uint nLength, out uint lpNumberOfEventsRead);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern uint WaitForSingleObject(IntPtr hHandle, uint dwMilliseconds);

        private static bool _enabled = false;
        private static uint _origInMode = 0;
        private static uint _origOutMode = 0;
        private static uint _prevButtons = 0;
        private static int _lastW = 0;
        private static int _lastH = 0;
        private static int _lastMouseX = -1;
        private static int _lastMouseY = -1;

        public static bool Enable()
        {
            try
            {
                IntPtr hIn = GetStdHandle(STD_INPUT_HANDLE);
                IntPtr hOut = GetStdHandle(STD_OUTPUT_HANDLE);
                if (!GetConsoleMode(hIn, out _origInMode)) return false;
                if (GetConsoleMode(hOut, out _origOutMode))
                {
                    SetConsoleMode(hOut, _origOutMode | ENABLE_VIRTUAL_TERMINAL_OUT);
                }

                // Clear QuickEdit & ProcessedInput (so Ctrl+C comes through cleanly as KeyEvent), enable Mouse + Window events
                uint newMode = (_origInMode | ENABLE_MOUSE_INPUT | ENABLE_WINDOW_INPUT | ENABLE_EXTENDED_FLAGS)
                               & ~(ENABLE_QUICK_EDIT_MODE | ENABLE_PROCESSED_INPUT);
                SetConsoleMode(hIn, newMode);

                _prevButtons = 0;
                _lastW = Console.WindowWidth;
                _lastH = Console.WindowHeight;
                _enabled = true;
                return true;
            }
            catch
            {
                _enabled = false;
                return false;
            }
        }

        public static void Disable()
        {
            if (!_enabled) return;
            try
            {
                IntPtr hIn = GetStdHandle(STD_INPUT_HANDLE);
                IntPtr hOut = GetStdHandle(STD_OUTPUT_HANDLE);
                SetConsoleMode(hIn, _origInMode);
                SetConsoleMode(hOut, _origOutMode);
            }
            catch { }
            finally { _enabled = false; }
        }

        public static InputEvent ReadNextEvent(int timeoutMs = -1)
        {
            if (!_enabled)
            {
                if (timeoutMs > 0)
                {
                    if (Console.IsInputRedirected)
                    {
                        System.Threading.Thread.Sleep(Math.Min(timeoutMs, 100));
                        return new InputEvent { Type = "Tick" };
                    }
                    DateTime end = DateTime.UtcNow.AddMilliseconds(timeoutMs);
                    while (!Console.KeyAvailable)
                    {
                        if (DateTime.UtcNow >= end) return new InputEvent { Type = "Tick" };
                        System.Threading.Thread.Sleep(25);
                    }
                }
                ConsoleKeyInfo ki = Console.ReadKey(true);
                return new InputEvent { Type = "Key", Key = ki.Key, KeyChar = ki.KeyChar, Modifiers = ki.Modifiers };
            }

            IntPtr hIn  = GetStdHandle(STD_INPUT_HANDLE);
            IntPtr hOut = GetStdHandle(STD_OUTPUT_HANDLE);
            INPUT_RECORD[] buf = new INPUT_RECORD[1];
            DateTime deadline = timeoutMs > 0 ? DateTime.UtcNow.AddMilliseconds(timeoutMs) : DateTime.MaxValue;

            while (true)
            {
                // Check for window resize (works in both ConHost and Windows Terminal)
                try
                {
                    int cw = Console.WindowWidth;
                    int ch = Console.WindowHeight;
                    if (cw != _lastW || ch != _lastH)
                    {
                        _lastW = cw;
                        _lastH = ch;
                        return new InputEvent { Type = "Resize" };
                    }
                }
                catch { }

                uint waitMs = 75;
                if (timeoutMs > 0)
                {
                    int rem = (int)(deadline - DateTime.UtcNow).TotalMilliseconds;
                    if (rem <= 0) return new InputEvent { Type = "Tick" };
                    waitMs = (uint)Math.Min(75, Math.Max(1, rem));
                }

                uint wait = WaitForSingleObject(hIn, waitMs);
                if (wait != 0) continue; // timeout -> loop to check resize / deadline

                uint readCount;
                if (!ReadConsoleInputW(hIn, buf, 1, out readCount) || readCount == 0)
                    continue;

                INPUT_RECORD rec = buf[0];
                if (rec.EventType == WINDOW_BUFFER_SIZE_EVENT)
                {
                    try { _lastW = Console.WindowWidth; _lastH = Console.WindowHeight; } catch { }
                    return new InputEvent { Type = "Resize" };
                }

                if (rec.EventType == KEY_EVENT)
                {
                    KEY_EVENT_RECORD ke = rec.KeyEvent;
                    if (ke.bKeyDown == 0) continue;
                    // Ignore pure modifier keys
                    ushort vk = ke.wVirtualKeyCode;
                    if (vk == 16 || vk == 17 || vk == 18 || vk == 20 || vk == 91 || vk == 92 || vk == 144 || vk == 145)
                        continue;

                    ConsoleModifiers mods = 0;
                    if ((ke.dwControlKeyState & (LEFT_ALT_PRESSED | RIGHT_ALT_PRESSED)) != 0)   mods |= ConsoleModifiers.Alt;
                    if ((ke.dwControlKeyState & (LEFT_CTRL_PRESSED | RIGHT_CTRL_PRESSED)) != 0) mods |= ConsoleModifiers.Control;
                    if ((ke.dwControlKeyState & SHIFT_PRESSED) != 0)                            mods |= ConsoleModifiers.Shift;

                    return new InputEvent
                    {
                        Type = "Key",
                        Key = (ConsoleKey)vk,
                        KeyChar = ke.UnicodeChar,
                        Modifiers = mods
                    };
                }

                if (rec.EventType == MOUSE_EVENT)
                {
                    MOUSE_EVENT_RECORD me = rec.MouseEvent;
                    uint btn = me.dwButtonState;
                    uint flg = me.dwEventFlags;

                    int vx = me.dwMousePosition.X;
                    int vy = me.dwMousePosition.Y;
                    CONSOLE_SCREEN_BUFFER_INFO csbi;
                    if (GetConsoleScreenBufferInfo(hOut, out csbi))
                    {
                        vx = me.dwMousePosition.X - csbi.srWindow.Left;
                        vy = me.dwMousePosition.Y - csbi.srWindow.Top;
                    }

                    if ((flg & MOUSE_WHEELED) != 0)
                    {
                        short delta = (short)(btn >> 16);
                        return new InputEvent
                        {
                            Type = "Mouse",
                            MouseAction = delta > 0 ? "WheelUp" : "WheelDown",
                            X = vx,
                            Y = vy
                        };
                    }

                    if ((flg & DOUBLE_CLICK) != 0 && (btn & 0x01) != 0)
                    {
                        _prevButtons = btn;
                        return new InputEvent { Type = "Mouse", MouseAction = "DoubleClick", X = vx, Y = vy };
                    }

                    if (flg == 0)
                    {
                        bool leftPressed  = ((btn & 0x01) != 0) && ((_prevButtons & 0x01) == 0);
                        bool rightPressed = ((btn & 0x02) != 0) && ((_prevButtons & 0x02) == 0);
                        _prevButtons = btn;

                        if (leftPressed)
                            return new InputEvent { Type = "Mouse", MouseAction = "Click", X = vx, Y = vy };
                        if (rightPressed)
                            return new InputEvent { Type = "Mouse", MouseAction = "RightClick", X = vx, Y = vy };
                    }
                    else if ((flg & MOUSE_MOVED) != 0)
                    {
                        _prevButtons = btn;
                        if (vx != _lastMouseX || vy != _lastMouseY)
                        {
                            _lastMouseX = vx;
                            _lastMouseY = vy;
                            return new InputEvent { Type = "Mouse", MouseAction = "Move", X = vx, Y = vy };
                        }
                    }
                    else
                    {
                        _prevButtons = btn;
                    }
                }
            }
        }
    }
}
'@ -ErrorAction Stop
}

#endregion

$script:ESC = [char]27

$script:Ansi = [ordered]@{
    Reset       = "$script:ESC[0m"
    Bold        = "$script:ESC[1m"
    Dim         = "$script:ESC[2m"
    Reverse     = "$script:ESC[7m"
    ClearScreen = "$script:ESC[48;2;13;13;15m$script:ESC[2J$script:ESC[H"
    Home        = "$script:ESC[H"
    HideCursor  = "$script:ESC[?25l"
    ShowCursor  = "$script:ESC[?25h"
    AltScreenOn = "$script:ESC[?1049h"
    AltScreenOff= "$script:ESC[?1049l"
    ClearToEol  = "$script:ESC[0K"
    ClearToEos  = "$script:ESC[0J"

    # OpenCode 24-bit TrueColor Foreground Palette
    FgWhite     = "$script:ESC[38;2;238;238;242m" # #EEEEF2 primary text
    FgLightGray = "$script:ESC[38;2;176;176;190m" # #B0B0BE secondary text
    FgGray      = "$script:ESC[38;2;106;106;124m" # #6A6A7C muted text
    FgBorder    = "$script:ESC[38;2;52;52;64m"    # #343440 hairline border
    FgAccent    = "$script:ESC[38;2;250;178;131m" # #FAB283 OpenCode warm peach accent
    FgCyan      = "$script:ESC[38;2;122;162;247m" # #7AA2F7 cool slate blue
    FgBlue      = "$script:ESC[38;2;122;162;247m" # #7AA2F7
    FgGreen     = "$script:ESC[38;2;127;216;143m" # #7FD88F soft mint green
    FgYellow    = "$script:ESC[38;2;245;167;66m"  # #F5A742 warm amber
    FgRed       = "$script:ESC[38;2;224;108;117m" # #E06C75 soft coral red
    FgMagenta   = "$script:ESC[38;2;187;154;247m" # #BB9AF7 soft lavender
    FgBlack     = "$script:ESC[38;2;13;13;15m"    # #0D0D0F dark ink on accent pills

    # OpenCode 24-bit TrueColor Background Surfaces
    BgCanvas    = "$script:ESC[48;2;13;13;15m"    # #0D0D0F base canvas
    BgHeader    = "$script:ESC[48;2;17;17;21m"    # #111115 header / status bar
    BgPanel     = "$script:ESC[48;2;20;20;25m"    # #141419 elevated panel
    BgButton    = "$script:ESC[48;2;28;28;35m"    # #1C1C23 subtle button chip
    BgHover     = "$script:ESC[48;2;46;46;59m"    # #2E2E3B crisp mouse hover highlight
    BgRowHover  = "$script:ESC[48;2;28;28;36m"    # #1C1C24 subtle row hover highlight
    BgSelect    = "$script:ESC[48;2;38;38;48m"    # #262630 active row highlight
    BgAccent    = "$script:ESC[48;2;250;178;131m" # #FAB283 OpenCode peach pill fill
    BgDarkBlue  = "$script:ESC[48;2;38;38;48m"
    BgCyan      = "$script:ESC[48;2;122;162;247m"
    BgDarkGray  = "$script:ESC[48;2;32;32;40m"
    BgRed       = "$script:ESC[48;2;224;108;117m"
    BgGreen     = "$script:ESC[48;2;127;216;143m"
    BgYellow    = "$script:ESC[48;2;245;167;66m"
}

function Enter-TuiScreen {
    try { [Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false) } catch { }
    try { [Console]::TreatControlCAsInput = $true } catch { }
    [void][VmmTuiNative.ConsoleInput]::Enable()
    [Console]::Write($script:Ansi.AltScreenOn + $script:Ansi.HideCursor + $script:Ansi.ClearScreen)
}

function Exit-TuiScreen {
    [VmmTuiNative.ConsoleInput]::Disable()
    try { [Console]::TreatControlCAsInput = $false } catch { }
    [Console]::Write($script:Ansi.Reset + $script:Ansi.ShowCursor + $script:Ansi.AltScreenOff)
}

function Get-TuiSize {
    $w = 120; $h = 30
    try {
        $cw = [Console]::WindowWidth
        $ch = [Console]::WindowHeight
        if ($cw -gt 0) { $w = $cw }
        if ($ch -gt 0) { $h = $ch }
    } catch { }
    return [pscustomobject]@{ Width = $w; Height = $h }
}

function Format-FitText {
    param(
        [string]$Text,
        [int]$Width,
        [switch]$RightAlign
    )
    if ($null -eq $Text) { $Text = '' }
    if ($Width -le 0) { return '' }
    $clean = $Text -replace '[\r\n\t]', ' '
    if ($clean.Length -gt $Width) {
        if ($Width -le 3) { return $clean.Substring(0, $Width) }
        return $clean.Substring(0, $Width - 1) + '…'
    }
    if ($RightAlign) { return $clean.PadLeft($Width) }
    return $clean.PadRight($Width)
}

$script:TuiDimBackground = $false

function Write-TuiBuffer {
    param([System.Text.StringBuilder]$Builder)
    $text = $Builder.ToString()
    if ($text.EndsWith("`r`n")) {
        $text = $text.Substring(0, $text.Length - 2)
    }
    if ($script:TuiDimBackground) {
        $plain = [regex]::Replace($text, '\x1b\[[0-9;?]*[A-Za-z]', '')
        $dimOn = "$script:ESC[48;2;8;8;10m$script:ESC[38;2;62;62;76m"
        $dimmed = ($plain -split "`r`n") | ForEach-Object { $dimOn + $_ + $script:Ansi.ClearToEol }
        [Console]::Write($script:Ansi.Home + ($dimmed -join "`r`n") + $dimOn + $script:Ansi.ClearToEos + $script:Ansi.Reset)
        return
    }
    [Console]::Write($script:Ansi.Home + $text + $script:Ansi.BgCanvas + $script:Ansi.ClearToEos + $script:Ansi.Reset)
}

function Clear-TuiViewport {
    [Console]::Write($script:Ansi.ClearScreen)
}

function Add-TuiLine {
    param(
        [System.Text.StringBuilder]$Sb,
        [string]$Text
    )
    [void]$Sb.Append($script:Ansi.BgCanvas)
    [void]$Sb.Append($Text)
    [void]$Sb.Append($script:Ansi.BgCanvas)
    [void]$Sb.Append($script:Ansi.ClearToEol)
    [void]$Sb.Append($script:Ansi.Reset)
    [void]$Sb.Append("`r`n")
}

function Read-TuiEvent {
    <#
    .SYNOPSIS
        Reads the next Key, Mouse, Resize, or Tick event. Throws OperationCanceledException on Ctrl+C.
    #>
    param([int]$TimeoutMs = -1)
    $ev = [VmmTuiNative.ConsoleInput]::ReadNextEvent($TimeoutMs)
    if ($ev.Type -eq 'Key' -and (($ev.Modifiers -band [ConsoleModifiers]::Control) -ne 0) -and $ev.Key -eq 'C') {
        throw [System.OperationCanceledException]::new('USER_CTRL_C')
    }
    if ($ev.Type -eq 'Resize') {
        Clear-TuiViewport
    }
    return $ev
}

function Read-TuiKey {
    <#
    .SYNOPSIS
        Backwards-compatible wrapper that waits for the next Key event.
    #>
    while ($true) {
        $ev = Read-TuiEvent
        if ($ev.Type -eq 'Key') { return $ev }
    }
}

function Build-ButtonBarLine {
    <#
    .SYNOPSIS
        Builds a clickable button bar line and outputs an object with Rendered (string) and Hitboxes (array of @{X1;X2;Value}).
    #>
    param(
        [hashtable[]]$Buttons,
        [int]$Width,
        [int]$StartCol = 2,
        [string]$HoveredValue = ''
    )
    $hitboxes = [System.Collections.Generic.List[object]]::new()
    $sb = [System.Text.StringBuilder]::new()
    [void]$sb.Append($script:Ansi.BgHeader)
    [void]$sb.Append(' ' * $StartCol)
    $col = $StartCol

    foreach ($btn in $Buttons) {
        $text = " $($btn.Label) "
        if (($col + $text.Length + 1) -gt $Width) { break }
        $isHover = (-not [string]::IsNullOrEmpty($HoveredValue)) -and ($btn.Value -eq $HoveredValue)
        if ($isHover) {
            $bg = $script:Ansi.BgHover
            $fg = $script:Ansi.Bold + $script:Ansi.FgAccent
        } else {
            $bg = if ($btn.ContainsKey('Bg') -and $btn.Bg) { $btn.Bg } else { $script:Ansi.BgButton }
            $fg = if ($btn.ContainsKey('Fg') -and $btn.Fg) { $btn.Fg } else { $script:Ansi.FgWhite }
        }

        [void]$sb.Append($bg + $fg + $text + $script:Ansi.Reset + $script:Ansi.BgHeader + ' ')
        [void]$hitboxes.Add([pscustomobject]@{
            X1    = $col
            X2    = $col + $text.Length - 1
            Value = $btn.Value
        })
        $col += $text.Length + 1
    }

    if ($col -lt $Width) {
        [void]$sb.Append(' ' * ($Width - $col))
    }

    return [pscustomobject]@{
        Rendered = $sb.ToString()
        Hitboxes = @($hitboxes)
    }
}

function Test-HitboxClick {
    param(
        [object[]]$Hitboxes,
        [int]$X
    )
    foreach ($hb in $Hitboxes) {
        if ($X -ge $hb.X1 -and $X -le $hb.X2) { return $hb.Value }
    }
    return $null
}

function Wrap-TuiText {
    param(
        [string]$Text,
        [int]$Width
    )
    if ($Width -lt 4) { $Width = 4 }
    if ([string]::IsNullOrEmpty($Text)) { return @('') }
    $clean = $Text -replace '[\r\n\t]', ' '
    $out = [System.Collections.Generic.List[string]]::new()
    $pos = 0
    while ($pos -lt $clean.Length) {
        $rem = $clean.Length - $pos
        if ($rem -le $Width) {
            [void]$out.Add($clean.Substring($pos))
            break
        }
        # Find last space within Width for clean word wrap
        $slice = $clean.Substring($pos, $Width)
        $sp = $slice.LastIndexOf(' ')
        if ($sp -gt [int]($Width * 0.3)) {
            [void]$out.Add($slice.Substring(0, $sp))
            $pos += $sp + 1
        } else {
            [void]$out.Add($slice)
            $pos += $Width
        }
    }
    return @($out)
}

$script:TuiBackgroundRenderer = $null

function Set-TuiBackgroundRenderer {
    param([scriptblock]$Renderer)
    $script:TuiBackgroundRenderer = $Renderer
}

function Invoke-TuiBackgroundPaint {
    if ($null -ne $script:TuiBackgroundRenderer) {
        $script:TuiDimBackground = $true
        try { & $script:TuiBackgroundRenderer } catch { }
        finally { $script:TuiDimBackground = $false }
    } else {
        Clear-TuiViewport
    }
}

function Write-TuiPopupAt {
    param(
        [int]$Left,
        [int]$Top,
        [string[]]$Lines
    )
    $sb = [System.Text.StringBuilder]::new()
    for ($i = 0; $i -lt $Lines.Count; $i++) {
        $r = $Top + $i + 1
        $c = $Left + 1
        [void]$sb.Append("$script:ESC[${r};${c}H")
        [void]$sb.Append($Lines[$i])
        [void]$sb.Append($script:Ansi.Reset)
    }
    [Console]::Write($sb.ToString())
}

function Format-BoxTop {
    param(
        [string]$Title,
        [int]$Width,
        [string]$BorderColor = $script:Ansi.FgBorder,
        [string]$TitleColor  = $script:Ansi.Bold + $script:Ansi.FgWhite,
        [string]$RightTag    = ''
    )
    if ($Width -lt 6) { return ('─' * [math]::Max(0, $Width)) }
    $inner = $Width - 2

    $showTag = (-not [string]::IsNullOrEmpty($RightTag)) -and (($inner - ($RightTag.Length + 2) - 4) -ge 1)
    $tagLen  = if ($showTag) { $RightTag.Length + 2 } else { 0 }
    $maxTitle = [math]::Max(1, $inner - $tagLen - 4)
    $tClean = if ($Title.Length -gt $maxTitle) { Format-FitText $Title $maxTitle } else { $Title }

    $leftPartLen = 2 + $tClean.Length + 1
    $dashCount = [math]::Max(0, $inner - $leftPartLen - $tagLen)

    $bg = $script:Ansi.BgPanel
    $res = $bg + $BorderColor + '┌─ ' + $TitleColor + $tClean + $script:Ansi.Reset + $bg + $BorderColor + ' ' + ('─' * $dashCount)
    if ($showTag) {
        $res += ' ' + $script:Ansi.FgAccent + $RightTag + $script:Ansi.Reset + $bg + $BorderColor + ' '
    }
    $res += '┐' + $script:Ansi.Reset
    return $res
}

function Format-BoxBottom {
    param(
        [int]$Width,
        [string]$BorderColor = $script:Ansi.FgBorder,
        [string]$Hint        = ''
    )
    if ($Width -lt 6) { return ('─' * [math]::Max(0, $Width)) }
    $inner = $Width - 2
    $bg = $script:Ansi.BgPanel
    if ([string]::IsNullOrEmpty($Hint) -or $inner -lt 10) {
        return ($bg + $BorderColor + '└' + ('─' * $inner) + '┘' + $script:Ansi.Reset)
    }
    $maxHint = $inner - 4
    $hClean = if ($Hint.Length -gt $maxHint) { Format-FitText $Hint $maxHint } else { $Hint }
    $dashes = [math]::Max(0, $inner - $hClean.Length - 3)
    return ($bg + $BorderColor + '└─ ' + $script:Ansi.FgGray + $hClean + $BorderColor + ' ' + ('─' * $dashes) + '┘' + $script:Ansi.Reset)
}

function Format-BoxRow {
    param(
        [string]$RenderedInner,
        [string]$BorderColor = $script:Ansi.FgBorder
    )
    $bg = $script:Ansi.BgPanel
    return ($bg + $BorderColor + '│' + $script:Ansi.Reset + $bg + $RenderedInner + $script:Ansi.Reset + $bg + $BorderColor + '│' + $script:Ansi.Reset)
}

function Format-BoxDivider {
    param(
        [string]$Title = '',
        [int]$Width,
        [string]$BorderColor = $script:Ansi.FgBorder,
        [string]$TitleColor  = $script:Ansi.Bold + $script:Ansi.FgLightGray
    )
    if ($Width -lt 6) { return ('─' * [math]::Max(0, $Width)) }
    $inner = $Width - 2
    $bg = $script:Ansi.BgPanel
    if ([string]::IsNullOrEmpty($Title) -or $inner -lt 8) {
        return ($bg + $BorderColor + '├' + ('─' * $inner) + '┤' + $script:Ansi.Reset)
    }
    $maxT = [math]::Max(1, $inner - 4)
    $tClean = if ($Title.Length -gt $maxT) { Format-FitText $Title $maxT } else { $Title }
    $dashes = [math]::Max(0, $inner - $tClean.Length - 3)
    return ($bg + $BorderColor + '├─ ' + $TitleColor + $tClean + $script:Ansi.Reset + $bg + $BorderColor + ' ' + ('─' * $dashes) + '┤' + $script:Ansi.Reset)
}

function Show-TuiBusyOverlay {
    param(
        [string]$Title = 'Working...',
        [string]$Message = 'Please wait...'
    )
    Invoke-TuiBackgroundPaint
    $size = Get-TuiSize
    # Compact, well-proportioned modal (max 62 cols) that wraps long messages onto multiple clean rows
    $maxW = [math]::Min([math]::Max(12, $size.Width - 2), 62)
    $boxW = [math]::Min($maxW, [math]::Max([math]::Min(44, $maxW), [math]::Max($Title.Length + 8, $Message.Length + 8)))
    if ($boxW -gt $size.Width) { $boxW = [math]::Max(8, $size.Width) }
    $innerW = [math]::Max(4, $boxW - 4)
    $msgLines = @(Wrap-TuiText -Text $Message -Width ([math]::Max(4, $innerW - 2)))
    $maxMsgLines = [math]::Max(1, $size.Height - 4)
    if ($msgLines.Count -gt $maxMsgLines) { $msgLines = @($msgLines[0..($maxMsgLines - 1)]) }
    $boxH = $msgLines.Count + 4
    $left = [math]::Max(0, [int][math]::Floor(($size.Width - $boxW) / 2))
    $top  = [math]::Max(0, [int][math]::Floor(($size.Height - $boxH) / 2))

    $lines = [System.Collections.Generic.List[string]]::new()
    [void]$lines.Add((Format-BoxTop -Title $Title -Width $boxW -BorderColor $script:Ansi.FgAccent -TitleColor ($script:Ansi.Bold + $script:Ansi.FgWhite)))
    [void]$lines.Add((Format-BoxRow -RenderedInner (' ' + (' ' * $innerW) + ' ') -BorderColor $script:Ansi.FgAccent))
    for ($mi = 0; $mi -lt $msgLines.Count; $mi++) {
        $prefix = if ($mi -eq 0) { $script:Ansi.FgAccent + '• ' } else { '  ' }
        [void]$lines.Add((Format-BoxRow -RenderedInner (' ' + $prefix + $script:Ansi.FgLightGray + (Format-FitText $msgLines[$mi] ($innerW - 2)) + ' ') -BorderColor $script:Ansi.FgAccent))
    }
    [void]$lines.Add((Format-BoxRow -RenderedInner (' ' + (' ' * $innerW) + ' ') -BorderColor $script:Ansi.FgAccent))
    [void]$lines.Add((Format-BoxBottom -Width $boxW -BorderColor $script:Ansi.FgAccent))
    Write-TuiPopupAt -Left $left -Top $top -Lines $lines.ToArray()
}

function Show-TuiSelectMenu {
    <#
    .SYNOPSIS
        Centered floating popup selector (OpenCode command-palette style).
        No verbose per-option description column — clean full labels only.
        Click outside popup or press Esc / Right-Click to dismiss.
    #>
    param(
        [string]$Title,
        [string]$Subtitle = '',
        [Parameter(Mandatory)][object[]]$Items
    )

    $selectable = [System.Collections.Generic.List[int]]::new()
    $maxLabelW = $Title.Length + 6
    for ($i = 0; $i -lt $Items.Count; $i++) {
        $it = $Items[$i]
        $isHdr = ($it -is [hashtable] -and [bool]$it['IsHeader']) -or ($it.PSObject.Properties['IsHeader'] -and $it.IsHeader)
        $isDis = ($it -is [hashtable] -and [bool]$it['Disabled']) -or ($it.PSObject.Properties['Disabled'] -and $it.Disabled)
        $lbl   = if ($it -is [hashtable]) { [string]$it['Label'] } else { [string]$it.Label }
        if (($lbl.Length + 12) -gt $maxLabelW) { $maxLabelW = $lbl.Length + 12 }
        if (-not $isHdr -and -not $isDis) { [void]$selectable.Add($i) }
    }
    if ($selectable.Count -eq 0) { return $null }

    $selPos = 0
    $scroll = 0
    $hoverBtn = ''
    $needBgPaint = $true
    $needDraw = $true

    while ($true) {
        if ($needBgPaint) {
            Invoke-TuiBackgroundPaint
            $needBgPaint = $false
            $needDraw = $true
        }

        if ($needDraw) {
            $size = Get-TuiSize
            $w = $size.Width; $h = $size.Height
            $currentIdx = $selectable[$selPos]

            $boxW = [math]::Max(16, [math]::Min($w - 2, [math]::Max(46, [math]::Min(74, $maxLabelW + 4))))
            if ($boxW -gt $w) { $boxW = [math]::Max(6, $w) }
            $innerW = $boxW - 2
            $subLines = @()
            if (-not [string]::IsNullOrWhiteSpace($Subtitle)) {
                $subLines = @(Wrap-TuiText -Text $Subtitle -Width ([math]::Max(4, $innerW - 4)))
                if ($h -le 18) {
                    $maxSub = [math]::Max(0, [math]::Min(2, $h - 5))
                    if ($maxSub -eq 0) { $subLines = @() }
                    elseif ($subLines.Count -gt $maxSub) { $subLines = @($subLines[0..($maxSub - 1)]) }
                }
            }
            $chromeRows = 4 + $subLines.Count
            $listHeight = [math]::Min($Items.Count, [math]::Max(1, $h - $chromeRows - 2))
            $boxH = $listHeight + $chromeRows

            $boxLeft = [math]::Max(0, [int][math]::Floor(($w - $boxW) / 2))
            $boxTop  = [math]::Max(0, [int][math]::Floor(($h - $boxH) / 2))

            if ($currentIdx -lt $scroll) { $scroll = $currentIdx }
            if ($currentIdx -ge ($scroll + $listHeight)) { $scroll = $currentIdx - $listHeight + 1 }
            $maxScroll = [math]::Max(0, $Items.Count - $listHeight)
            $scroll = [math]::Max(0, [math]::Min($scroll, $maxScroll))

            $lines = [System.Collections.Generic.List[string]]::new()
            [void]$lines.Add((Format-BoxTop -Title $Title -Width $boxW -BorderColor $script:Ansi.FgAccent -TitleColor ($script:Ansi.Bold + $script:Ansi.FgWhite) -RightTag 'esc'))
            foreach ($sl in $subLines) {
                [void]$lines.Add((Format-BoxRow -RenderedInner ($script:Ansi.BgHeader + $script:Ansi.FgGray + (Format-FitText "  $sl" $innerW)) -BorderColor $script:Ansi.FgAccent))
            }

            $listStartY = $boxTop + $lines.Count
            $rowToItemIdx = @{}
            $rendered = 0
            for ($i = $scroll; $i -lt $Items.Count -and $rendered -lt $listHeight; $i++) {
                $item = $Items[$i]
                $isHdr = if ($item -is [hashtable]) { [bool]$item['IsHeader'] } else { [bool]($item.PSObject.Properties['IsHeader'] -and $item.IsHeader) }
                $isDis = if ($item -is [hashtable]) { [bool]$item['Disabled'] } else { [bool]($item.PSObject.Properties['Disabled'] -and $item.Disabled) }
                $label = if ($item -is [hashtable]) { [string]$item['Label'] } else { [string]$item.Label }
                $hk    = if ($item -is [hashtable]) { [string]$item['Hotkey'] } elseif ($item.PSObject.Properties['Hotkey']) { [string]$item.Hotkey } else { '' }
                $color = if ($item -is [hashtable]) { [string]$item['Color'] } elseif ($item.PSObject.Properties['Color']) { [string]$item.Color } else { '' }

                $screenRow = $listStartY + $rendered
                if (-not $isHdr -and -not $isDis) { $rowToItemIdx[$screenRow] = $i }

                if ($isHdr) {
                    $hdrClean = ($label -replace '^[─\s]+|[─\s]+$', '')
                    [void]$lines.Add((Format-BoxDivider -Title $hdrClean -Width $boxW -BorderColor $script:Ansi.FgAccent -TitleColor ($script:Ansi.Bold + $script:Ansi.FgAccent)))
                } else {
                    $hkTag = if ($hk) { "[$hk] " } else { '    ' }
                    $bodyText = Format-FitText ($hkTag + $label) ($innerW - 3)
                    if ($i -eq $currentIdx) {
                        $rowIn = $script:Ansi.BgSelect + $script:Ansi.FgAccent + '▌ ' + $script:Ansi.Bold + $script:Ansi.FgWhite + $bodyText + ' '
                        [void]$lines.Add((Format-BoxRow -RenderedInner $rowIn -BorderColor $script:Ansi.FgAccent))
                    } elseif ($isDis) {
                        $rowIn = $script:Ansi.FgBorder + '  ' + $bodyText + ' '
                        [void]$lines.Add((Format-BoxRow -RenderedInner $rowIn -BorderColor $script:Ansi.FgAccent))
                    } else {
                        $fg = if ($color) { $color } else { $script:Ansi.FgWhite }
                        if ($hk) {
                            $lblOnly = Format-FitText $label ($innerW - 3 - $hkTag.Length)
                            $rowIn = '  ' + $script:Ansi.FgAccent + $hkTag + $fg + $lblOnly + ' '
                        } else {
                            $rowIn = '  ' + $fg + $bodyText + ' '
                        }
                        [void]$lines.Add((Format-BoxRow -RenderedInner $rowIn -BorderColor $script:Ansi.FgAccent))
                    }
                }
                $rendered++
            }

            [void]$lines.Add((Format-BoxDivider -Width $boxW -BorderColor $script:Ansi.FgAccent))
            $footerY = $boxTop + $lines.Count
            $bar = Build-ButtonBarLine -Width $innerW -StartCol 2 -HoveredValue $hoverBtn -Buttons @(
                @{ Label = 'enter select'; Value = 'SELECT'; Bg = $script:Ansi.BgAccent; Fg = $script:Ansi.Bold + $script:Ansi.FgBlack }
                @{ Label = 'esc close';    Value = 'BACK';   Bg = $script:Ansi.BgButton; Fg = $script:Ansi.FgLightGray }
            )
            [void]$lines.Add((Format-BoxRow -RenderedInner $bar.Rendered -BorderColor $script:Ansi.FgAccent))
            [void]$lines.Add((Format-BoxBottom -Width $boxW -BorderColor $script:Ansi.FgAccent))

            Write-TuiPopupAt -Left $boxLeft -Top $boxTop -Lines $lines.ToArray()
            $needDraw = $false
        }

        $ev = Read-TuiEvent
        if ($ev.Type -eq 'Resize') { $needBgPaint = $true; continue }

        if ($ev.Type -eq 'Mouse') {
            if ($ev.MouseAction -eq 'Move') {
                $newHoverBtn = ''
                if ($ev.X -ge $boxLeft -and $ev.X -lt ($boxLeft + $boxW)) {
                    if ($ev.Y -eq $footerY) {
                        $h = Test-HitboxClick -Hitboxes $bar.Hitboxes -X ($ev.X - ($boxLeft + 1))
                        if ($h) { $newHoverBtn = $h }
                    } elseif ($rowToItemIdx.ContainsKey($ev.Y)) {
                        $targetIdx = $rowToItemIdx[$ev.Y]
                        $newPos = $selectable.IndexOf($targetIdx)
                        if ($newPos -ge 0 -and $newPos -ne $selPos) {
                            $selPos = $newPos
                            $needDraw = $true
                        }
                    }
                }
                if ($newHoverBtn -ne $hoverBtn) {
                    $hoverBtn = $newHoverBtn
                    $needDraw = $true
                }
                continue
            }
            if ($ev.MouseAction -eq 'RightClick') { return $null }
            if ($ev.MouseAction -eq 'WheelUp')    { $selPos = ($selPos - 1 + $selectable.Count) % $selectable.Count; $needDraw = $true; continue }
            if ($ev.MouseAction -eq 'WheelDown')  { $selPos = ($selPos + 1) % $selectable.Count; $needDraw = $true; continue }
            if ($ev.MouseAction -in @('Click','DoubleClick')) {
                if ($ev.X -lt $boxLeft -or $ev.X -ge ($boxLeft + $boxW) -or $ev.Y -lt $boxTop -or $ev.Y -ge ($boxTop + $boxH)) {
                    return $null
                }
                if ($ev.Y -eq $footerY) {
                    $relX = $ev.X - ($boxLeft + 1)
                    $hit = Test-HitboxClick -Hitboxes $bar.Hitboxes -X $relX
                    if ($hit -eq 'BACK') { return $null }
                    if ($hit -eq 'SELECT') {
                        $chosen = $Items[$selectable[$selPos]]
                        if ($chosen -is [hashtable]) { return $chosen['Value'] } else { return $chosen.Value }
                    }
                } elseif ($rowToItemIdx.ContainsKey($ev.Y)) {
                    $idx = $rowToItemIdx[$ev.Y]
                    $chosen = $Items[$idx]
                    if ($chosen -is [hashtable]) { return $chosen['Value'] } else { return $chosen.Value }
                }
            }
            continue
        }

        if (($ev.Modifiers -band ([ConsoleModifiers]::Control -bor [ConsoleModifiers]::Alt)) -ne 0) {
            continue
        }

        $needDraw = $true
        switch ($ev.Key) {
            'UpArrow'   { $selPos = ($selPos - 1 + $selectable.Count) % $selectable.Count }
            'DownArrow' { $selPos = ($selPos + 1) % $selectable.Count }
            'PageUp'    { $selPos = [math]::Max(0, $selPos - 6) }
            'PageDown'  { $selPos = [math]::Min($selectable.Count - 1, $selPos + 6) }
            'Home'      { $selPos = 0 }
            'End'       { $selPos = $selectable.Count - 1 }
            'Enter'     {
                $chosen = $Items[$selectable[$selPos]]
                if ($chosen -is [hashtable]) { return $chosen['Value'] } else { return $chosen.Value }
            }
            'Escape'    { return $null }
            default {
                $ch = $ev.KeyChar.ToString()
                if (-not [string]::IsNullOrWhiteSpace($ch)) {
                    foreach ($idx in $selectable) {
                        $it = $Items[$idx]
                        $hk = if ($it -is [hashtable]) { [string]$it['Hotkey'] } elseif ($it.PSObject.Properties['Hotkey']) { [string]$it.Hotkey } else { '' }
                        if ($hk -and $hk -ieq $ch) {
                            if ($it -is [hashtable]) { return $it['Value'] } else { return $it.Value }
                        }
                    }
                }
            }
        }
    }
}

function Show-TuiMultiSelect {
    <#
    .SYNOPSIS
        Centered floating multi-select popup with keyboard + mouse click/wheel + resize support.
    #>
    param(
        [string]$Title,
        [string]$Subtitle = '',
        [Parameter(Mandatory)][object[]]$Items
    )
    if ($Items.Count -eq 0) { return ,@() }

    $checked = [bool[]]::new($Items.Count)
    $maxW = $Title.Length + 18
    for ($i = 0; $i -lt $Items.Count; $i++) {
        $pre = if ($Items[$i] -is [hashtable]) { [bool]$Items[$i]['Checked'] } elseif ($Items[$i].PSObject.Properties['Checked']) { [bool]$Items[$i].Checked } else { $false }
        $checked[$i] = $pre
        $lbl = if ($Items[$i] -is [hashtable]) { [string]$Items[$i]['Label'] } else { [string]$Items[$i].Label }
        $dsc = if ($Items[$i] -is [hashtable]) { [string]$Items[$i]['Description'] } elseif ($Items[$i].PSObject.Properties['Description']) { [string]$Items[$i].Description } else { '' }
        $rowLen = $lbl.Length + $(if ($dsc) { $dsc.Length + 4 } else { 0 }) + 10
        if ($rowLen -gt $maxW) { $maxW = $rowLen }
    }

    $cursor = 0
    $scroll = 0
    $hoverBtn = ''
    $needBgPaint = $true
    $needDraw = $true

    while ($true) {
        if ($needBgPaint) {
            Invoke-TuiBackgroundPaint
            $needBgPaint = $false
            $needDraw = $true
        }

        if ($needDraw) {
            $size = Get-TuiSize
            $w = $size.Width; $h = $size.Height
            $boxW = [math]::Max(16, [math]::Min($w - 2, [math]::Max(52, [math]::Min(80, $maxW + 4))))
            if ($boxW -gt $w) { $boxW = [math]::Max(6, $w) }
            $innerW = $boxW - 2
            $subLines = @()
            if (-not [string]::IsNullOrWhiteSpace($Subtitle)) {
                $subLines = @(Wrap-TuiText -Text $Subtitle -Width ([math]::Max(4, $innerW - 4)))
                if ($h -le 18) {
                    $maxSub = [math]::Max(0, [math]::Min(2, $h - 5))
                    if ($maxSub -eq 0) { $subLines = @() }
                    elseif ($subLines.Count -gt $maxSub) { $subLines = @($subLines[0..($maxSub - 1)]) }
                }
            }
            $chromeRows = 4 + $subLines.Count
            $listH = [math]::Min($Items.Count, [math]::Max(1, $h - $chromeRows - 2))
            $boxH  = $listH + $chromeRows
            $boxLeft = [math]::Max(0, [int][math]::Floor(($w - $boxW) / 2))
            $boxTop  = [math]::Max(0, [int][math]::Floor(($h - $boxH) / 2))

            if ($cursor -lt $scroll) { $scroll = $cursor }
            if ($cursor -ge ($scroll + $listH)) { $scroll = $cursor - $listH + 1 }
            $maxScroll = [math]::Max(0, $Items.Count - $listH)
            $scroll = [math]::Max(0, [math]::Min($scroll, $maxScroll))

            $selCount = @($checked | Where-Object { $_ }).Count
            $lines = [System.Collections.Generic.List[string]]::new()
            [void]$lines.Add((Format-BoxTop -Title $Title -Width $boxW -BorderColor $script:Ansi.FgAccent -TitleColor ($script:Ansi.Bold + $script:Ansi.FgWhite) -RightTag "$selCount selected"))
            foreach ($sl in $subLines) {
                [void]$lines.Add((Format-BoxRow -RenderedInner ($script:Ansi.BgHeader + $script:Ansi.FgGray + (Format-FitText "  $sl" $innerW)) -BorderColor $script:Ansi.FgAccent))
            }

            $listStartY = $boxTop + $lines.Count
            $rowToIdx = @{}
            $rendered = 0
            for ($i = $scroll; $i -lt $Items.Count -and $rendered -lt $listH; $i++) {
                $item  = $Items[$i]
                $label = if ($item -is [hashtable]) { [string]$item['Label'] } else { [string]$item.Label }
                $desc  = if ($item -is [hashtable]) { [string]$item['Description'] } elseif ($item.PSObject.Properties['Description']) { [string]$item.Description } else { '' }
                $box   = if ($checked[$i]) { '[x]' } else { '[ ]' }
                $rowToIdx[$listStartY + $rendered] = $i

                $combined = if ($desc) { "$box $label  ·  $desc" } else { "$box $label" }
                $fit = Format-FitText $combined ($innerW - 3)

                if ($i -eq $cursor) {
                    $rowIn = $script:Ansi.BgSelect + $script:Ansi.FgAccent + '▌ ' + $script:Ansi.Bold + $script:Ansi.FgWhite + $fit + ' '
                    [void]$lines.Add((Format-BoxRow -RenderedInner $rowIn -BorderColor $script:Ansi.FgAccent))
                } elseif ($checked[$i]) {
                    $rowIn = '  ' + $script:Ansi.FgGreen + $fit + ' '
                    [void]$lines.Add((Format-BoxRow -RenderedInner $rowIn -BorderColor $script:Ansi.FgAccent))
                } else {
                    $rowIn = '  ' + $script:Ansi.FgLightGray + $fit + ' '
                    [void]$lines.Add((Format-BoxRow -RenderedInner $rowIn -BorderColor $script:Ansi.FgAccent))
                }
                $rendered++
            }

            [void]$lines.Add((Format-BoxDivider -Width $boxW -BorderColor $script:Ansi.FgAccent))
            $footerY = $boxTop + $lines.Count
            $bar = Build-ButtonBarLine -Width $innerW -StartCol 2 -HoveredValue $hoverBtn -Buttons @(
                @{ Label = 'enter confirm'; Value = 'CONFIRM'; Bg = $script:Ansi.BgAccent; Fg = $script:Ansi.Bold + $script:Ansi.FgBlack }
                @{ Label = 'a toggle all';  Value = 'ALL' }
                @{ Label = 'esc cancel';    Value = 'CANCEL' }
            )
            [void]$lines.Add((Format-BoxRow -RenderedInner $bar.Rendered -BorderColor $script:Ansi.FgAccent))
            [void]$lines.Add((Format-BoxBottom -Width $boxW -BorderColor $script:Ansi.FgAccent))

            Write-TuiPopupAt -Left $boxLeft -Top $boxTop -Lines $lines.ToArray()
            $needDraw = $false
        }

        $ev = Read-TuiEvent
        if ($ev.Type -eq 'Resize') { $needBgPaint = $true; continue }

        if ($ev.Type -eq 'Mouse') {
            if ($ev.MouseAction -eq 'Move') {
                $newHoverBtn = ''
                if ($ev.X -ge $boxLeft -and $ev.X -lt ($boxLeft + $boxW)) {
                    if ($ev.Y -eq $footerY) {
                        $h = Test-HitboxClick -Hitboxes $bar.Hitboxes -X ($ev.X - ($boxLeft + 1))
                        if ($h) { $newHoverBtn = $h }
                    } elseif ($rowToIdx.ContainsKey($ev.Y)) {
                        $idx = $rowToIdx[$ev.Y]
                        if ($idx -ne $cursor) { $cursor = $idx; $needDraw = $true }
                    }
                }
                if ($newHoverBtn -ne $hoverBtn) { $hoverBtn = $newHoverBtn; $needDraw = $true }
                continue
            }
            if ($ev.MouseAction -eq 'RightClick') { return $null }
            if ($ev.MouseAction -eq 'WheelUp')    { $cursor = ($cursor - 1 + $Items.Count) % $Items.Count; $needDraw = $true; continue }
            if ($ev.MouseAction -eq 'WheelDown')  { $cursor = ($cursor + 1) % $Items.Count; $needDraw = $true; continue }
            if ($ev.MouseAction -in @('Click','DoubleClick')) {
                if ($ev.X -lt $boxLeft -or $ev.X -ge ($boxLeft + $boxW) -or $ev.Y -lt $boxTop -or $ev.Y -ge ($boxTop + $boxH)) {
                    return $null
                }
                if ($ev.Y -eq $footerY) {
                    $relX = $ev.X - ($boxLeft + 1)
                    $hit = Test-HitboxClick -Hitboxes $bar.Hitboxes -X $relX
                    if ($hit -eq 'CANCEL') { return $null }
                    if ($hit -eq 'ALL') {
                        $anyUnchecked = $checked -contains $false
                        for ($i = 0; $i -lt $checked.Count; $i++) { $checked[$i] = $anyUnchecked }
                        $needDraw = $true
                    }
                    if ($hit -eq 'CONFIRM') {
                        $out = [System.Collections.Generic.List[object]]::new()
                        for ($i = 0; $i -lt $Items.Count; $i++) {
                            if ($checked[$i]) {
                                $v = if ($Items[$i] -is [hashtable]) { $Items[$i]['Value'] } else { $Items[$i].Value }
                                [void]$out.Add($v)
                            }
                        }
                        return ,@($out)
                    }
                } elseif ($rowToIdx.ContainsKey($ev.Y)) {
                    $idx = $rowToIdx[$ev.Y]
                    $cursor = $idx
                    $checked[$idx] = -not $checked[$idx]
                    $needDraw = $true
                }
            }
            continue
        }

        if (($ev.Modifiers -band ([ConsoleModifiers]::Control -bor [ConsoleModifiers]::Alt)) -ne 0) {
            continue
        }

        $needDraw = $true
        switch ($ev.Key) {
            'UpArrow'   { $cursor = ($cursor - 1 + $Items.Count) % $Items.Count }
            'DownArrow' { $cursor = ($cursor + 1) % $Items.Count }
            'Spacebar'  { $checked[$cursor] = -not $checked[$cursor] }
            'A' {
                $anyUnchecked = $checked -contains $false
                for ($i = 0; $i -lt $checked.Count; $i++) { $checked[$i] = $anyUnchecked }
            }
            'Enter' {
                $out = [System.Collections.Generic.List[object]]::new()
                for ($i = 0; $i -lt $Items.Count; $i++) {
                    if ($checked[$i]) {
                        $v = if ($Items[$i] -is [hashtable]) { $Items[$i]['Value'] } else { $Items[$i].Value }
                        [void]$out.Add($v)
                    }
                }
                return ,@($out)
            }
            'Escape' { return $null }
        }
    }
}

function Show-TuiConfirm {
    <#
    .SYNOPSIS
        Centered floating confirmation popup dialog.
    #>
    param(
        [string]$Title,
        [string[]]$Lines,
        [string]$ConfirmLabel = 'Confirm',
        [string]$CancelLabel  = 'Cancel',
        [switch]$Danger
    )
    $selectedYes = $false # Always default to Cancel for safety!
    $scroll = 0
    $maxScroll = 0
    $hoverBtn = ''
    $needBgPaint = $true
    $needDraw = $true

    while ($true) {
        if ($needBgPaint) {
            Invoke-TuiBackgroundPaint
            $needBgPaint = $false
            $needDraw = $true
        }

        if ($needDraw) {
            $size = Get-TuiSize
            $w = $size.Width; $h = $size.Height
            $borderCol = if ($Danger) { $script:Ansi.FgRed } else { $script:Ansi.FgAccent }

            $maxLineW = $Title.Length + 10
            foreach ($ln in $Lines) { if (($ln.Length + 6) -gt $maxLineW) { $maxLineW = $ln.Length + 6 } }
            $boxW = [math]::Max(16, [math]::Min($w - 2, [math]::Max(48, [math]::Min(74, $maxLineW))))
            if ($boxW -gt $w) { $boxW = [math]::Max(6, $w) }
            $innerW = $boxW - 2

            $wrapped = [System.Collections.Generic.List[string]]::new()
            foreach ($ln in $Lines) {
                if ([string]::IsNullOrEmpty($ln)) { [void]$wrapped.Add('') }
                else { foreach ($wl in @(Wrap-TuiText -Text $ln -Width ([math]::Max(6, $innerW - 4)))) { [void]$wrapped.Add($wl) } }
            }

            $maxBody = [math]::Min([math]::Max(1, $wrapped.Count), [math]::Max(1, $h - 6))
            $boxH = $maxBody + 4
            $boxLeft = [math]::Max(0, [int][math]::Floor(($w - $boxW) / 2))
            $boxTop  = [math]::Max(0, [int][math]::Floor(($h - $boxH) / 2))

            $maxScroll = [math]::Max(0, $wrapped.Count - $maxBody)
            if ($scroll -gt $maxScroll) { $scroll = $maxScroll }
            if ($scroll -lt 0) { $scroll = 0 }

            $outLines = [System.Collections.Generic.List[string]]::new()
            $posTag = if ($wrapped.Count -gt $maxBody) { "$($scroll + 1)-$([math]::Min($wrapped.Count, $scroll + $maxBody))/$($wrapped.Count)" } else { 'esc' }
            [void]$outLines.Add((Format-BoxTop -Title $Title -Width $boxW -BorderColor $borderCol -TitleColor ($script:Ansi.Bold + $(if ($Danger) { $script:Ansi.FgRed } else { $script:Ansi.FgWhite })) -RightTag $posTag))
            for ($i = 0; $i -lt $maxBody; $i++) {
                $idx = $scroll + $i
                $ln = if ($idx -lt $wrapped.Count) { $wrapped[$idx] } else { '' }
                $fg = if ($ln -match '\[DELETE\]') { $script:Ansi.FgRed } elseif ($ln -match '\[PROTECTED\]') { $script:Ansi.FgGreen } else { $script:Ansi.FgLightGray }
                [void]$outLines.Add((Format-BoxRow -RenderedInner ('  ' + $fg + (Format-FitText $ln ($innerW - 4)) + '  ') -BorderColor $borderCol))
            }
            [void]$outLines.Add((Format-BoxDivider -Width $boxW -BorderColor $borderCol))

            $btnRowY = $boxTop + $outLines.Count
            $yesBg = if ($selectedYes) { if ($Danger) { $script:Ansi.BgRed } else { $script:Ansi.BgAccent } } else { $script:Ansi.BgButton }
            $yesFg = if ($selectedYes) { $script:Ansi.Bold + $script:Ansi.FgBlack } else { $script:Ansi.FgWhite }
            $noBg  = if (-not $selectedYes) { $script:Ansi.BgAccent } else { $script:Ansi.BgButton }
            $noFg  = if (-not $selectedYes) { $script:Ansi.Bold + $script:Ansi.FgBlack } else { $script:Ansi.FgGray }

            $bar = Build-ButtonBarLine -Width $innerW -StartCol 2 -HoveredValue $hoverBtn -Buttons @(
                @{ Label = "y $ConfirmLabel"; Value = 'YES'; Bg = $yesBg; Fg = $yesFg }
                @{ Label = "n $CancelLabel";  Value = 'NO';  Bg = $noBg;  Fg = $noFg }
            )
            [void]$outLines.Add((Format-BoxRow -RenderedInner $bar.Rendered -BorderColor $borderCol))
            $hintTxt = if ($maxScroll -gt 0) { '↑/↓ scroll · ←/→ switch · enter confirm · esc cancel' } else { '←/→ switch · enter confirm · esc cancel' }
            [void]$outLines.Add((Format-BoxBottom -Width $boxW -BorderColor $borderCol -Hint $hintTxt))

            Write-TuiPopupAt -Left $boxLeft -Top $boxTop -Lines $outLines.ToArray()
            $needDraw = $false
        }

        $ev = Read-TuiEvent
        if ($ev.Type -eq 'Resize') { $needBgPaint = $true; continue }

        if ($ev.Type -eq 'Mouse') {
            if ($ev.MouseAction -eq 'Move') {
                $newHover = ''
                if ($ev.Y -eq $btnRowY -and $ev.X -ge $boxLeft -and $ev.X -lt ($boxLeft + $boxW)) {
                    $h = Test-HitboxClick -Hitboxes $bar.Hitboxes -X ($ev.X - ($boxLeft + 1))
                    if ($h) { $newHover = $h }
                }
                if ($newHover -ne $hoverBtn) { $hoverBtn = $newHover; $needDraw = $true }
                continue
            }
            if ($ev.MouseAction -eq 'RightClick') { return $false }
            if ($ev.MouseAction -eq 'WheelUp')    { if ($maxScroll -gt 0) { $scroll = [math]::Max(0, $scroll - 3); $needDraw = $true }; continue }
            if ($ev.MouseAction -eq 'WheelDown')  { if ($maxScroll -gt 0) { $scroll = [math]::Min($maxScroll, $scroll + 3); $needDraw = $true }; continue }
            if ($ev.MouseAction -in @('Click','DoubleClick')) {
                if ($ev.X -lt $boxLeft -or $ev.X -ge ($boxLeft + $boxW) -or $ev.Y -lt $boxTop -or $ev.Y -ge ($boxTop + $boxH)) {
                    return $false
                }
                if ($ev.Y -eq $btnRowY) {
                    $relX = $ev.X - ($boxLeft + 1)
                    $hit = Test-HitboxClick -Hitboxes $bar.Hitboxes -X $relX
                    if ($hit -eq 'YES') { return $true }
                    if ($hit -eq 'NO')  { return $false }
                }
            }
            continue
        }

        if (($ev.Modifiers -band ([ConsoleModifiers]::Control -bor [ConsoleModifiers]::Alt)) -ne 0) {
            continue
        }

        $needDraw = $true
        switch ($ev.Key) {
            'UpArrow'    { $scroll = [math]::Max(0, $scroll - 1) }
            'DownArrow'  { $scroll = [math]::Min($maxScroll, $scroll + 1) }
            'PageUp'     { $scroll = [math]::Max(0, $scroll - 8) }
            'PageDown'   { $scroll = [math]::Min($maxScroll, $scroll + 8) }
            'Home'       { $scroll = 0 }
            'End'        { $scroll = $maxScroll }
            'LeftArrow'  { $selectedYes = $true }
            'RightArrow' { $selectedYes = $false }
            'Tab'        { $selectedYes = -not $selectedYes }
            'Y'          { return $true }
            'N'          { return $false }
            'Escape'     { return $false }
            'Enter'      { return $selectedYes }
        }
    }
}

function Show-TuiTextViewer {
    <#
    .SYNOPSIS
        Centered floating scrollable popup viewer (Inspect VM, Wi-Fi Status, Logs, Driver Output).
    #>
    param(
        [string]$Title,
        [string[]]$Lines,
        [string]$AccentColor = $script:Ansi.FgAccent
    )
    $scroll = 0
    if ($null -eq $Lines -or $Lines.Count -eq 0) { $Lines = @('(empty)') }
    $hoverBtn = ''
    $needBgPaint = $true
    $needDraw = $true

    while ($true) {
        if ($needBgPaint) {
            Invoke-TuiBackgroundPaint
            $needBgPaint = $false
            $needDraw = $true
        }

        if ($needDraw) {
            $size = Get-TuiSize
            $w = $size.Width; $h = $size.Height
            $boxW = [math]::Max(16, [math]::Min($w - 2, [math]::Max(58, [math]::Min(94, [int]($w * 0.78)))))
            if ($boxW -gt $w) { $boxW = [math]::Max(6, $w) }
            $innerW = $boxW - 2
            $textW  = [math]::Max(1, $innerW - 4)

            # Word-wrap long paths/commands onto multiple lines so nothing is ever truncated
            $wrappedEntries = [System.Collections.Generic.List[object]]::new()
            foreach ($ln in $Lines) {
                $fg = $script:Ansi.FgLightGray
                if ($ln -match '^\s*(×|\[ERROR\]|FAIL)|Broken|Missing') { $fg = $script:Ansi.FgRed }
                elseif ($ln -match '^\s*(▲|\[WARN\]|Warning|Skipped)')  { $fg = $script:Ansi.FgYellow }
                elseif ($ln -match '^\s*(•|■|\[OK\]|Success|Running)')  { $fg = $script:Ansi.FgGreen }
                elseif ($ln -match '^===')                              { $fg = $script:Ansi.Bold + $script:Ansi.FgAccent }

                if ([string]::IsNullOrEmpty($ln)) {
                    [void]$wrappedEntries.Add([pscustomobject]@{ Text = ''; Color = $fg })
                } else {
                    foreach ($wl in @(Wrap-TuiText -Text $ln -Width $textW)) {
                        [void]$wrappedEntries.Add([pscustomobject]@{ Text = $wl; Color = $fg })
                    }
                }
            }

            $bodyH = [math]::Min([math]::Max(1, $wrappedEntries.Count), [math]::Max(1, $h - 6))
            $boxH = $bodyH + 4
            $boxLeft = [math]::Max(0, [int][math]::Floor(($w - $boxW) / 2))
            $boxTop  = [math]::Max(0, [int][math]::Floor(($h - $boxH) / 2))

            $maxScroll = [math]::Max(0, $wrappedEntries.Count - $bodyH)
            if ($scroll -gt $maxScroll) { $scroll = $maxScroll }
            if ($scroll -lt 0) { $scroll = 0 }

            $outLines = [System.Collections.Generic.List[string]]::new()
            $posTag = if ($wrappedEntries.Count -gt $bodyH) { "$($scroll + 1)-$([math]::Min($wrappedEntries.Count, $scroll + $bodyH))/$($wrappedEntries.Count)" } else { 'esc' }
            [void]$outLines.Add((Format-BoxTop -Title $Title -Width $boxW -BorderColor $AccentColor -TitleColor ($script:Ansi.Bold + $script:Ansi.FgWhite) -RightTag $posTag))

            for ($i = 0; $i -lt $bodyH; $i++) {
                $idx = $scroll + $i
                if ($idx -lt $wrappedEntries.Count) {
                    $ent = $wrappedEntries[$idx]
                    [void]$outLines.Add((Format-BoxRow -RenderedInner ('  ' + $ent.Color + (Format-FitText $ent.Text $textW) + '  ') -BorderColor $AccentColor))
                } else {
                    [void]$outLines.Add((Format-BoxRow -RenderedInner (' ' * $innerW) -BorderColor $AccentColor))
                }
            }

            [void]$outLines.Add((Format-BoxDivider -Width $boxW -BorderColor $AccentColor))
            $footerY = $boxTop + $outLines.Count
            $bar = Build-ButtonBarLine -Width $innerW -StartCol 2 -HoveredValue $hoverBtn -Buttons @(
                @{ Label = 'esc close'; Value = 'CLOSE'; Bg = $script:Ansi.BgAccent; Fg = $script:Ansi.Bold + $script:Ansi.FgBlack }
                @{ Label = '▲ pgup';    Value = 'PGUP' }
                @{ Label = '▼ pgdn';    Value = 'PGDN' }
            )
            [void]$outLines.Add((Format-BoxRow -RenderedInner $bar.Rendered -BorderColor $AccentColor))
            [void]$outLines.Add((Format-BoxBottom -Width $boxW -BorderColor $AccentColor -Hint 'wheel scroll · click outside or esc to close'))

            Write-TuiPopupAt -Left $boxLeft -Top $boxTop -Lines $outLines.ToArray()
            $needDraw = $false
        }

        $ev = Read-TuiEvent
        if ($ev.Type -eq 'Resize') { $needBgPaint = $true; continue }

        if ($ev.Type -eq 'Mouse') {
            if ($ev.MouseAction -eq 'Move') {
                $newHover = ''
                if ($ev.Y -eq $footerY -and $ev.X -ge $boxLeft -and $ev.X -lt ($boxLeft + $boxW)) {
                    $h = Test-HitboxClick -Hitboxes $bar.Hitboxes -X ($ev.X - ($boxLeft + 1))
                    if ($h) { $newHover = $h }
                }
                if ($newHover -ne $hoverBtn) { $hoverBtn = $newHover; $needDraw = $true }
                continue
            }
            if ($ev.MouseAction -eq 'RightClick') { return }
            if ($ev.MouseAction -eq 'WheelUp')    { $scroll -= 3; $needDraw = $true; continue }
            if ($ev.MouseAction -eq 'WheelDown')  { $scroll += 3; $needDraw = $true; continue }
            if ($ev.MouseAction -in @('Click','DoubleClick')) {
                if ($ev.X -lt $boxLeft -or $ev.X -ge ($boxLeft + $boxW) -or $ev.Y -lt $boxTop -or $ev.Y -ge ($boxTop + $boxH)) {
                    return
                }
                if ($ev.Y -eq $footerY) {
                    $relX = $ev.X - ($boxLeft + 1)
                    $hit = Test-HitboxClick -Hitboxes $bar.Hitboxes -X $relX
                    if ($hit -eq 'CLOSE') { return }
                    if ($hit -eq 'PGUP')  { $scroll -= $bodyH; $needDraw = $true }
                    if ($hit -eq 'PGDN')  { $scroll += $bodyH; $needDraw = $true }
                }
            }
            continue
        }

        if (($ev.Modifiers -band ([ConsoleModifiers]::Control -bor [ConsoleModifiers]::Alt)) -ne 0) {
            continue
        }

        $needDraw = $true
        switch ($ev.Key) {
            'UpArrow'   { $scroll-- }
            'DownArrow' { $scroll++ }
            'PageUp'    { $scroll -= $bodyH }
            'PageDown'  { $scroll += $bodyH }
            'Home'      { $scroll = 0 }
            'End'       { $scroll = $maxScroll }
            'Enter'     { return }
            'Escape'    { return }
            'Q'         { return }
        }
    }
}

function Show-TuiForm {
    <#
    .SYNOPSIS
        Centered floating popup form with typed fields ('text' | 'int' | 'toggle' | 'choice').
    #>
    param(
        [string]$Title,
        [string]$Subtitle = '',
        [Parameter(Mandatory)][hashtable[]]$Fields,
        [string]$SubmitLabel = 'Create'
    )

    $values = [ordered]@{}
    foreach ($f in $Fields) { $values[$f.Name] = $f.Value }

    $rowCount = $Fields.Count + 1
    $cursor = 0
    $scroll = 0
    $submitFocused = $true
    $errorMsg = ''
    $hoverField = -1
    $hoverBtn = ''
    $lastBoxH = 0
    $needBgPaint = $true
    $needDraw = $true
    $rowToFieldIdx = @{}

    $validateAndReturn = {
        for ($fi = 0; $fi -lt $Fields.Count; $fi++) {
            $fld = $Fields[$fi]
            if ($fld.Type -eq 'int') {
                $parsed = 0
                if (-not [int]::TryParse([string]$values[$fld.Name], [ref]$parsed)) {
                    return [pscustomobject]@{ Ok = $false; Err = "$($fld.Label) must be a valid integer." }
                }
                if ($fld.ContainsKey('Min') -and $parsed -lt $fld.Min) {
                    return [pscustomobject]@{ Ok = $false; Err = "$($fld.Label) must be >= $($fld.Min)." }
                }
                if ($fld.ContainsKey('Max') -and $parsed -gt $fld.Max) {
                    return [pscustomobject]@{ Ok = $false; Err = "$($fld.Label) must be <= $($fld.Max)." }
                }
                $values[$fld.Name] = $parsed
            }
        }
        return [pscustomobject]@{ Ok = $true; Err = '' }
    }

    while ($true) {
        if ($needBgPaint) {
            Invoke-TuiBackgroundPaint
            $needBgPaint = $false
            $needDraw = $true
        }

        if ($needDraw) {
            $size = Get-TuiSize
            $w = $size.Width; $h = $size.Height
            $boxW = [math]::Max(20, [math]::Min($w - 2, [math]::Max(56, [math]::Min(74, [int]($w * 0.65)))))
            if ($boxW -gt $w) { $boxW = [math]::Max(6, $w) }
            $innerW = $boxW - 2
            $wrapW  = [math]::Max(1, $innerW - 4)

            $hintLine = if ($errorMsg) { "× $errorMsg" }
                        elseif ($cursor -lt $Fields.Count -and $Fields[$cursor]['Help']) { $Fields[$cursor]['Help'] }
                        else { 'click field · type / ←/→ / space edit · esc cancel' }
            $hintLines = @(Wrap-TuiText -Text $hintLine -Width $wrapW)
            $maxHintLines = if ($h -le 5) { 0 } elseif ($h -le 18) { 1 } else { 3 }
            if ($maxHintLines -eq 0) { $hintLines = @() }
            elseif ($hintLines.Count -gt $maxHintLines) { $hintLines = @($hintLines[0..($maxHintLines - 1)]) }

            $subLines = @()
            if (-not [string]::IsNullOrWhiteSpace($Subtitle)) {
                $subLines = @(Wrap-TuiText -Text $Subtitle -Width $wrapW)
                if ($h -le 18) {
                    $maxSub = [math]::Max(0, [math]::Min(2, $h - 5 - $hintLines.Count))
                    if ($maxSub -eq 0) { $subLines = @() }
                    elseif ($subLines.Count -gt $maxSub) { $subLines = @($subLines[0..($maxSub - 1)]) }
                }
            }

            $chromeRows = 4 + $subLines.Count + $hintLines.Count
            $fieldVisH  = [math]::Min($Fields.Count, [math]::Max(1, $h - $chromeRows - 2))
            $boxH       = $fieldVisH + $chromeRows
            if ($lastBoxH -gt 0 -and $boxH -ne $lastBoxH) { Invoke-TuiBackgroundPaint }
            $lastBoxH = $boxH
            $boxLeft = [math]::Max(0, [int][math]::Floor(($w - $boxW) / 2))
            $boxTop  = [math]::Max(0, [int][math]::Floor(($h - $boxH) / 2))

            $maxFieldScroll = [math]::Max(0, $Fields.Count - $fieldVisH)
            if ($cursor -lt $Fields.Count) {
                if ($cursor -lt $scroll) { $scroll = $cursor }
                if ($cursor -ge ($scroll + $fieldVisH)) { $scroll = $cursor - $fieldVisH + 1 }
            }
            if ($scroll -gt $maxFieldScroll) { $scroll = $maxFieldScroll }
            if ($scroll -lt 0) { $scroll = 0 }

            $availFieldW = [math]::Max(2, $innerW - 4)
            $labelW      = [math]::Max(1, [math]::Min(24, [math]::Min($availFieldW - 1, [int]($innerW * 0.42))))
            $valW        = [math]::Max(1, $availFieldW - $labelW)

            $outLines = [System.Collections.Generic.List[string]]::new()
            $formTag  = if ($Fields.Count -gt $fieldVisH) { "$($scroll + 1)-$([math]::Min($Fields.Count, $scroll + $fieldVisH))/$($Fields.Count)" } else { 'esc' }
            [void]$outLines.Add((Format-BoxTop -Title $Title -Width $boxW -BorderColor $script:Ansi.FgAccent -TitleColor ($script:Ansi.Bold + $script:Ansi.FgWhite) -RightTag $formTag))
            foreach ($sl in $subLines) {
                [void]$outLines.Add((Format-BoxRow -RenderedInner ($script:Ansi.BgHeader + $script:Ansi.FgGray + (Format-FitText "  $sl" $innerW)) -BorderColor $script:Ansi.FgAccent))
            }

            $fieldStartY = $boxTop + $outLines.Count
            $rowToFieldIdx = @{}
            $renderedFields = 0
            for ($i = $scroll; $i -lt $Fields.Count -and $renderedFields -lt $fieldVisH; $i++) {
                $f = $Fields[$i]
                $val = $values[$f.Name]
                $isFocused = ($i -eq $cursor)
                $isHovered = ($i -eq $hoverField)
                $rowToFieldIdx[$fieldStartY + $renderedFields] = $i

                $displayVal = switch ($f.Type) {
                    'toggle' { if ($val) { '[x] yes' } else { '[ ] no' } }
                    'choice' { "◄ $val ►" }
                    default  {
                        if (-not $isFocused -and $f.ContainsKey('DisplayAliasValue') -and ([string]$val -eq [string]$f['DisplayAliasValue'])) {
                            [string]$f['DisplayAliasLabel']
                        } else {
                            [string]$val
                        }
                    }
                }

                $lblStr = Format-FitText ($f.Label + ':') $labelW
                $valStr = Format-FitText $displayVal $valW

                if ($isFocused) {
                    $rowIn = $script:Ansi.BgSelect + $script:Ansi.FgAccent + '▌ ' + $script:Ansi.Bold + $script:Ansi.FgWhite + $lblStr + ' ' + $script:Ansi.FgAccent + $valStr + ' '
                    [void]$outLines.Add((Format-BoxRow -RenderedInner $rowIn -BorderColor $script:Ansi.FgAccent))
                } elseif ($isHovered) {
                    $vc = if ($f.Type -eq 'toggle') { if ($val) { $script:Ansi.FgGreen } else { $script:Ansi.FgLightGray } } else { $script:Ansi.FgWhite }
                    $rowIn = $script:Ansi.BgRowHover + '  ' + $script:Ansi.FgWhite + $lblStr + ' ' + $vc + $valStr + ' '
                    [void]$outLines.Add((Format-BoxRow -RenderedInner $rowIn -BorderColor $script:Ansi.FgAccent))
                } else {
                    $vc = if ($f.Type -eq 'toggle') { if ($val) { $script:Ansi.FgGreen } else { $script:Ansi.FgGray } } else { $script:Ansi.FgWhite }
                    $rowIn = '  ' + $script:Ansi.FgLightGray + $lblStr + ' ' + $vc + $valStr + ' '
                    [void]$outLines.Add((Format-BoxRow -RenderedInner $rowIn -BorderColor $script:Ansi.FgAccent))
                }
                $renderedFields++
            }

            [void]$outLines.Add((Format-BoxDivider -Width $boxW -BorderColor $script:Ansi.FgAccent))

            $actionY = $boxTop + $outLines.Count
            $onActions = ($cursor -eq $Fields.Count)
            $subBg = if ($onActions -and $submitFocused) { $script:Ansi.BgAccent } else { $script:Ansi.BgButton }
            $subFg = if ($onActions -and $submitFocused) { $script:Ansi.Bold + $script:Ansi.FgBlack } else { $script:Ansi.FgAccent }
            $canBg = if ($onActions -and -not $submitFocused) { $script:Ansi.BgAccent } else { $script:Ansi.BgButton }
            $canFg = if ($onActions -and -not $submitFocused) { $script:Ansi.Bold + $script:Ansi.FgBlack } else { $script:Ansi.FgGray }

            $bar = Build-ButtonBarLine -Width $innerW -StartCol 2 -HoveredValue $hoverBtn -Buttons @(
                @{ Label = $SubmitLabel; Value = 'SUBMIT'; Bg = $subBg; Fg = $subFg }
                @{ Label = 'Cancel';     Value = 'CANCEL'; Bg = $canBg; Fg = $canFg }
            )
            [void]$outLines.Add((Format-BoxRow -RenderedInner $bar.Rendered -BorderColor $script:Ansi.FgAccent))

            $hintColor = if ($errorMsg) { $script:Ansi.FgRed } else { $script:Ansi.FgGray }
            foreach ($hl in $hintLines) {
                [void]$outLines.Add((Format-BoxRow -RenderedInner ('  ' + $hintColor + (Format-FitText $hl $wrapW) + '  ') -BorderColor $script:Ansi.FgAccent))
            }
            [void]$outLines.Add((Format-BoxBottom -Width $boxW -BorderColor $script:Ansi.FgAccent))

            Write-TuiPopupAt -Left $boxLeft -Top $boxTop -Lines $outLines.ToArray()
            $needDraw = $false
        }

        $ev = Read-TuiEvent
        if ($ev.Type -eq 'Resize') { $needBgPaint = $true; continue }

        if ($ev.Type -eq 'Mouse') {
            if ($ev.MouseAction -eq 'Move') {
                $newHF = -1; $newHB = ''
                if ($ev.X -ge $boxLeft -and $ev.X -lt ($boxLeft + $boxW)) {
                    if ($rowToFieldIdx.ContainsKey($ev.Y)) {
                        $newHF = $rowToFieldIdx[$ev.Y]
                    } elseif ($ev.Y -eq $actionY) {
                        $h = Test-HitboxClick -Hitboxes $bar.Hitboxes -X ($ev.X - ($boxLeft + 1))
                        if ($h) { $newHB = $h }
                    }
                }
                if ($newHF -ne $hoverField -or $newHB -ne $hoverBtn) {
                    $hoverField = $newHF; $hoverBtn = $newHB; $needDraw = $true
                }
                continue
            }
            $errorMsg = ''
            if ($ev.MouseAction -eq 'RightClick') { return $null }
            if ($ev.MouseAction -eq 'WheelUp')    { $cursor = ($cursor - 1 + $rowCount) % $rowCount; $needDraw = $true; continue }
            if ($ev.MouseAction -eq 'WheelDown')  { $cursor = ($cursor + 1) % $rowCount; $needDraw = $true; continue }
            if ($ev.MouseAction -in @('Click','DoubleClick')) {
                if ($ev.X -lt $boxLeft -or $ev.X -ge ($boxLeft + $boxW) -or $ev.Y -lt $boxTop -or $ev.Y -ge ($boxTop + $boxH)) {
                    return $null
                }
                if ($rowToFieldIdx.ContainsKey($ev.Y)) {
                    $idx = $rowToFieldIdx[$ev.Y]
                    $cursor = $idx
                    $f = $Fields[$idx]
                    if ($f.Type -eq 'toggle') {
                        $values[$f.Name] = -not [bool]$values[$f.Name]
                    } elseif ($f.Type -eq 'choice') {
                        $opts = @($f.Options)
                        if ($opts.Count -gt 0) {
                            $oi = [array]::IndexOf($opts, $values[$f.Name])
                            if ($oi -lt 0) { $oi = 0 }
                            $values[$f.Name] = $opts[($oi + 1) % $opts.Count]
                        }
                    }
                    $needDraw = $true
                } elseif ($ev.Y -eq $actionY) {
                    $relX = $ev.X - ($boxLeft + 1)
                    $hit = Test-HitboxClick -Hitboxes $bar.Hitboxes -X $relX
                    if ($hit -eq 'SUBMIT') {
                        $vr = & $validateAndReturn
                        if ($vr.Ok) { return $values }
                        $errorMsg = $vr.Err
                        $needDraw = $true
                    } elseif ($hit -eq 'CANCEL') {
                        return $null
                    }
                }
            }
            continue
        }

        if (($ev.Modifiers -band ([ConsoleModifiers]::Control -bor [ConsoleModifiers]::Alt)) -ne 0) {
            continue
        }

        $errorMsg = ''
        $needDraw = $true

        if ($ev.Key -eq 'Escape') { return $null }
        if ($ev.Key -eq 'UpArrow') { $cursor = ($cursor - 1 + $rowCount) % $rowCount; continue }
        if ($ev.Key -eq 'DownArrow' -or $ev.Key -eq 'Tab') { $cursor = ($cursor + 1) % $rowCount; continue }

        if ($cursor -eq $Fields.Count) {
            switch ($ev.Key) {
                'LeftArrow'  { $submitFocused = $true }
                'RightArrow' { $submitFocused = $false }
                'Enter' {
                    if (-not $submitFocused) { return $null }
                    $vr = & $validateAndReturn
                    if ($vr.Ok) { return $values }
                    $errorMsg = $vr.Err
                }
            }
            continue
        }

        $f = $Fields[$cursor]
        switch ($f.Type) {
            'toggle' {
                if ($ev.Key -in @('Spacebar','LeftArrow','RightArrow','Enter')) {
                    $values[$f.Name] = -not [bool]$values[$f.Name]
                }
            }
            'choice' {
                $opts = @($f.Options)
                if ($opts.Count -gt 0) {
                    $idx = [array]::IndexOf($opts, $values[$f.Name])
                    if ($idx -lt 0) { $idx = 0 }
                    if ($ev.Key -eq 'LeftArrow') {
                        $idx = ($idx - 1 + $opts.Count) % $opts.Count
                        $values[$f.Name] = $opts[$idx]
                    } elseif ($ev.Key -in @('RightArrow','Spacebar','Enter')) {
                        $idx = ($idx + 1) % $opts.Count
                        $values[$f.Name] = $opts[$idx]
                    }
                }
            }
            'int' {
                $cur = [string]$values[$f.Name]
                if ($ev.Key -eq 'Backspace') {
                    if ($cur.Length -gt 0) { $values[$f.Name] = $cur.Substring(0, $cur.Length - 1) }
                } elseif ($ev.Key -eq 'Enter') {
                    $cursor = ($cursor + 1) % $rowCount
                } elseif ($ev.Key -eq 'LeftArrow') {
                    $n = 0; if ([int]::TryParse($cur, [ref]$n)) {
                        $step = if ($f.ContainsKey('Step')) { $f.Step } else { 1 }
                        $min  = if ($f.ContainsKey('Min')) { $f.Min } else { 0 }
                        $values[$f.Name] = [math]::Max($min, $n - $step)
                    }
                } elseif ($ev.Key -eq 'RightArrow') {
                    $n = 0; if ([int]::TryParse($cur, [ref]$n)) {
                        $step = if ($f.ContainsKey('Step')) { $f.Step } else { 1 }
                        $max  = if ($f.ContainsKey('Max')) { $f.Max } else { 999999 }
                        $values[$f.Name] = [math]::Min($max, $n + $step)
                    }
                } elseif ($ev.KeyChar -match '^\d$') {
                    $values[$f.Name] = $cur + $ev.KeyChar
                }
            }
            'text' {
                $cur = [string]$values[$f.Name]
                if ($ev.Key -eq 'Backspace') {
                    if ($cur.Length -gt 0) { $values[$f.Name] = $cur.Substring(0, $cur.Length - 1) }
                } elseif ($ev.Key -eq 'Enter') {
                    $cursor = ($cursor + 1) % $rowCount
                } elseif ($ev.KeyChar -ne [char]0 -and -not [char]::IsControl($ev.KeyChar)) {
                    $values[$f.Name] = $cur + $ev.KeyChar
                }
            }
        }
    }
}

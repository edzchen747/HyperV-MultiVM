#Requires AutoHotkey v2.0
#SingleInstance Force

; Never show a blocking error modal on an unattended VM
OnError((err, mode) => (ExitApp(99), -1))

parsecExe := "C:\Program Files\Parsec\parsecd.exe"
userBin   := "C:\ProgramData\Parsec\user.bin"

ResolveEnvFilePath() {
    ; 1. Explicit CLI argument (either full .env path or VMChannel folder path)
    if (A_Args.Length >= 1 && Trim(A_Args[1]) != "") {
        arg := RTrim(Trim(A_Args[1]), "\")
        if (SubStr(StrLower(arg), -4) = "\.env" || SubStr(StrLower(arg), -3) = ".env") {
            return arg
        }
        return arg "\.env"
    }

    ; 2. Read HostName & ChannelShareName from guest-config.json (or host.json) next to this script
    candidates := [A_ScriptDir "\guest-config.json", A_ScriptDir "\host.json"]
    for cfgPath in candidates {
        if !FileExist(cfgPath) {
            continue
        }
        try {
            jsonText := FileRead(cfgPath, "UTF-8")
            hostName := ""
            shareName := "VMChannel"
            if RegExMatch(jsonText, '"HostName"\s*:\s*"([^"]+)"', &mHost) {
                hostName := Trim(mHost[1])
            }
            if RegExMatch(jsonText, '"ChannelShareName"\s*:\s*"([^"]+)"', &mShare) {
                shareName := Trim(mShare[1])
            }
            if (hostName != "") {
                return "\\" hostName "\" shareName "\.env"
            }
        } catch {
        }
    }

    ; 3. Fallback: .env in parent directory (if launched directly from \\Host\VMChannel\MultiVMSetup)
    parentEnv := A_ScriptDir "\..\.env"
    if FileExist(parentEnv) {
        return parentEnv
    }
    return ""
}

IsSignedIn() {
    try {
        return FileExist(userBin) && FileGetSize(userBin) > 0
    } catch {
        return false
    }
}

LoadEnv(path) {
    env := Map()
    if (path = "" || !FileExist(path)) {
        return env
    }
    raw := FileRead(path, "UTF-8")
    for line in StrSplit(raw, "`n", "`r") {
        trimmed := Trim(line)
        if (trimmed = "" || SubStr(trimmed, 1, 1) = "#") {
            continue
        }
        eqPos := InStr(trimmed, "=")
        if (eqPos <= 1) {
            continue
        }
        key := Trim(SubStr(trimmed, 1, eqPos - 1))
        val := SubStr(trimmed, eqPos + 1)
        if (StrLen(val) >= 2) {
            firstCh := SubStr(val, 1, 1)
            lastCh  := SubStr(val, -1)
            if ((firstCh = '"' && lastCh = '"') || (firstCh = "'" && lastCh = "'")) {
                val := SubStr(val, 2, StrLen(val) - 2)
            }
        }
        env[key] := val
    }
    return env
}

; If already signed in, nothing to do
if IsSignedIn() {
    ExitApp(0)
}

if !FileExist(parsecExe) {
    ExitApp(2)
}

envFile := ResolveEnvFilePath()
env := LoadEnv(envFile)

; Support optional per-VM credential overrides: PARSEC_EMAIL_<VMNAME> / PARSEC_PASSWORD_<VMNAME>
; (where hyphens/spaces in computer name are replaced with underscores, uppercase)
vmKey := StrUpper(RegExReplace(A_ComputerName, "[^A-Za-z0-9]", "_"))
emailKey := "PARSEC_EMAIL_" vmKey
passKey  := "PARSEC_PASSWORD_" vmKey

email := ""
password := ""
if (env.Has(emailKey) && env.Has(passKey) && env[emailKey] != "" && env[passKey] != "") {
    email    := env[emailKey]
    password := env[passKey]
} else if (env.Has("PARSEC_EMAIL") && env.Has("PARSEC_PASSWORD") && env["PARSEC_EMAIL"] != "" && env["PARSEC_PASSWORD"] != "") {
    email    := env["PARSEC_EMAIL"]
    password := env["PARSEC_PASSWORD"]
} else {
    ExitApp(4)
}

; Launch Parsec directly
try {
    Run('"' parsecExe '"')
} catch {
    ExitApp(2)
}

; Wait up to 30 seconds for the Parsec window to appear
hwnd := WinWait("ahk_exe parsecd.exe", , 30)
if !hwnd {
    ExitApp(1)
}

; Bring window to foreground and maximize
try {
    WinActivate("ahk_id " hwnd)
    if !WinWaitActive("ahk_id " hwnd, , 10) {
        ExitApp(3)
    }
    WinMaximize("ahk_id " hwnd)
} catch {
    ; Continue and re-verify focus below
}

; Allow Parsec login UI to finish rendering and focusing the email field
Sleep(3000)

; Strictly verify Parsec is focused right before typing credentials
try {
    WinActivate("ahk_id " hwnd)
} catch {
    ExitApp(3)
}
if !WinWaitActive("ahk_id " hwnd, , 5) {
    ExitApp(3)
}

; Clear any pre-filled email and send literally
Send("^a{BackSpace}")
Sleep(150)
SendText(email)
Sleep(400)
Send("{Tab}")
Sleep(400)

; Re-verify focus immediately before typing password so it can never leak to another window
if !WinActive("ahk_id " hwnd) {
    ExitApp(3)
}

Send("^a{BackSpace}")
Sleep(150)
SendText(password)
Sleep(400)
Send("{Enter}")

; Wait up to 25 seconds (64-bit tick count) for Parsec to authenticate and write user.bin
startTick := DllCall("GetTickCount64", "UInt64")
while ((DllCall("GetTickCount64", "UInt64") - startTick) < 25000) {
    if IsSignedIn() {
        ; Give parsecd.exe a moment to finish flushing user.bin before caller restarts service
        Sleep(1500)
        ExitApp(0)
    }
    Sleep(500)
}

; Not signed in yet (e.g., waiting for email IP approval)
ExitApp(1)

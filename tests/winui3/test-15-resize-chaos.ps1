# test-15-resize-chaos.ps1 — Adversarial resize, OSC 8 reflow, UI stall, handle leak & startup-close chaos test
# Manages its own isolated process (matches ONLY its own PID). Never touches any other Ghostty window.

$ErrorActionPreference = 'Stop'
$testName = "test-15-resize-chaos"

Import-Module "$PSScriptRoot\test-helpers.psm1" -Force

Add-Type @"
using System;
using System.Runtime.InteropServices;

public static class Win32Chaos15 {
    public delegate bool EnumWindowsProc(IntPtr hWnd, IntPtr lParam);
    [DllImport("user32.dll")] public static extern bool EnumWindows(EnumWindowsProc lpEnumFunc, IntPtr lParam);
    [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint lpdwProcessId);
    [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr hWnd);
    [DllImport("user32.dll", SetLastError = true)] public static extern bool SetWindowPos(IntPtr hWnd, IntPtr hWndInsertAfter, int X, int Y, int cx, int cy, uint uFlags);
    [DllImport("user32.dll", SetLastError = true)] public static extern bool GetWindowRect(IntPtr hWnd, out RECT lpRect);
    [DllImport("user32.dll")] public static extern bool ShowWindowAsync(IntPtr hWnd, int nCmdShow);
    [DllImport("user32.dll")] public static extern bool PostMessageW(IntPtr hWnd, uint Msg, IntPtr wParam, IntPtr lParam);
    [DllImport("user32.dll")] public static extern uint GetGuiResources(IntPtr hProcess, uint uiFlags);
    [StructLayout(LayoutKind.Sequential)] public struct RECT { public int Left, Top, Right, Bottom; }

    public const uint SWP_NOMOVE = 0x0002;
    public const uint SWP_NOZORDER = 0x0004;
    public const uint SWP_NOACTIVATE = 0x0010;
    public const int SW_SHOWMINNOACTIVE = 7;
    public const int SW_SHOWNOACTIVATE = 4;
    public const uint WM_ENTERSIZEMOVE = 0x0231;
    public const uint WM_EXITSIZEMOVE = 0x0232;
    public const uint WM_CLOSE = 0x0010;
    public const uint GR_GDIOBJECTS = 0;
    public const uint GR_USEROBJECTS = 1;

    public static IntPtr FindMainWindowForPid(uint targetPid) {
        IntPtr found = IntPtr.Zero;
        EnumWindows((hWnd, lParam) => {
            uint pid;
            GetWindowThreadProcessId(hWnd, out pid);
            if (pid == targetPid && IsWindowVisible(hWnd)) {
                RECT r;
                GetWindowRect(hWnd, out r);
                if ((r.Right - r.Left) > 100 && (r.Bottom - r.Top) > 100) {
                    found = hWnd;
                    return false;
                }
            }
            return true;
        }, IntPtr.Zero);
        return found;
    }
}
"@

$exePath = Join-Path $PSScriptRoot "..\..\zig-out-winui3\bin\ghostty.exe"
$exePath = (Resolve-Path $exePath -ErrorAction Stop).Path
$psExe = "C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe"
$flags = [Win32Chaos15]::SWP_NOACTIVATE -bor [Win32Chaos15]::SWP_NOZORDER -bor [Win32Chaos15]::SWP_NOMOVE

# --- Phase A: OSC 8 explicit-ID + CJK + 42-step drag-resize + tiny + min/restore + GUI handle bound ---
$cmd = @'
$e = [char]27
for ($p = 0; $p -lt 350; $p++) {
    Write-Host ("line_{0:D4} " + ("あいうえお漢字ABC123 " * 4) -f $p)
}
Write-Host ("{0}]8;;https://a.example/0000{0}\L0{0}]8;;{0}\" -f $e)
for ($i = 0; $i -lt 80; $i++) {
    $id = ("id_{0:D9}" -f $i)
    $uri = ("https://e.co/{0:D7}" -f $i)
    Write-Host ("{0}]8;id={1};{2}{0}\Link_{3} テキスト{0}]8;;{0}\" -f $e, $id, $uri, $i)
}
Start-Sleep -Seconds 30
'@
$encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($cmd))
$proc = Start-Process -FilePath $exePath -ArgumentList @("-e", $psExe, "-NoProfile", "-EncodedCommand", $encoded) -PassThru -WindowStyle Normal
$pid1 = [uint32]$proc.Id
$log1 = Get-GhosttyLogPath -ProcessId $pid1

try {
    $hwnd = [IntPtr]::Zero
    for ($i = 0; $i -lt 100; $i++) {
        if ($proc.HasExited) { break }
        $hwnd = [Win32Chaos15]::FindMainWindowForPid($pid1)
        if ($hwnd -ne [IntPtr]::Zero) { break }
        Start-Sleep -Milliseconds 100
    }
    Test-Assert -Condition ($hwnd -ne [IntPtr]::Zero) -Message "$testName - main HWND appeared for PID=$pid1"

    Start-Sleep -Milliseconds 1800
    $gdiBefore = [Win32Chaos15]::GetGuiResources($proc.Handle, [Win32Chaos15]::GR_GDIOBJECTS)
    $userBefore = [Win32Chaos15]::GetGuiResources($proc.Handle, [Win32Chaos15]::GR_USEROBJECTS)

    $sw = [Diagnostics.Stopwatch]::StartNew()
    [void][Win32Chaos15]::PostMessageW($hwnd, [Win32Chaos15]::WM_ENTERSIZEMOVE, [IntPtr]::Zero, [IntPtr]::Zero)
    Start-Sleep -Milliseconds 40
    for ($w = 1200; $w -ge 200; $w -= 50) {
        if ($proc.HasExited) { break }
        [void][Win32Chaos15]::SetWindowPos($hwnd, [IntPtr]::Zero, 0, 0, $w, [int]($w * 0.65), $flags)
        Start-Sleep -Milliseconds 20
    }
    for ($w = 200; $w -le 1200; $w += 50) {
        if ($proc.HasExited) { break }
        [void][Win32Chaos15]::SetWindowPos($hwnd, [IntPtr]::Zero, 0, 0, $w, [int]($w * 0.65), $flags)
        Start-Sleep -Milliseconds 20
    }
    [void][Win32Chaos15]::PostMessageW($hwnd, [Win32Chaos15]::WM_EXITSIZEMOVE, [IntPtr]::Zero, [IntPtr]::Zero)
    $sw.Stop()

    Test-Assert -Condition (-not $proc.HasExited) -Message "$testName - survived 42-step OSC 8 + CJK drag-resize"
    Test-Assert -Condition ($sw.ElapsedMilliseconds -lt 8000) -Message "$testName - drag-resize coalesced without UI stall ($($sw.ElapsedMilliseconds)ms < 8000ms)"

    foreach ($s in @(@(136,39), @(140,42), @(800,600))) {
        [void][Win32Chaos15]::SetWindowPos($hwnd, [IntPtr]::Zero, 0, 0, $s[0], $s[1], $flags)
        Start-Sleep -Milliseconds 80
    }
    [void][Win32Chaos15]::ShowWindowAsync($hwnd, [Win32Chaos15]::SW_SHOWMINNOACTIVE)
    Start-Sleep -Milliseconds 250
    [void][Win32Chaos15]::ShowWindowAsync($hwnd, [Win32Chaos15]::SW_SHOWNOACTIVATE)
    Start-Sleep -Milliseconds 250

    Test-Assert -Condition (-not $proc.HasExited) -Message "$testName - survived extreme tiny + minimize/restore"

    $gdiAfter = [Win32Chaos15]::GetGuiResources($proc.Handle, [Win32Chaos15]::GR_GDIOBJECTS)
    $userAfter = [Win32Chaos15]::GetGuiResources($proc.Handle, [Win32Chaos15]::GR_USEROBJECTS)
    $gdiDelta = [int]$gdiAfter - [int]$gdiBefore
    $userDelta = [int]$userAfter - [int]$userBefore
    Write-Host "  GUI handles delta: GDI=$gdiDelta ($gdiBefore->$gdiAfter) USER=$userDelta ($userBefore->$userAfter)" -ForegroundColor DarkGray
    Test-Assert -Condition ($gdiDelta -lt 100 -and $userDelta -lt 100) -Message "$testName - no GUI handle leak during resize (GDI delta=$gdiDelta, USER delta=$userDelta)"
} finally {
    if (-not $proc.HasExited) {
        Stop-Process -Id $pid1 -Force -ErrorAction SilentlyContinue
        $proc.WaitForExit(3000) | Out-Null
    }
}

if (Test-Path $log1) {
    $fatal = Select-String -Path $log1 -Pattern "panic:|Segmentation fault|0xC0000005|0x80000003|ui_stall"
    Test-Assert -Condition (-not $fatal) -Message "$testName - zero panics, segfaults, or ui_stall in debug log"
}

# --- Phase B: Close-during-startup race (dumpVisualTreeRoot / timer teardown) ---
foreach ($delay in 150, 500) {
    $p2 = Start-Process -FilePath $exePath -PassThru -WindowStyle Normal
    $pid2 = [uint32]$p2.Id
    $log2 = Get-GhosttyLogPath -ProcessId $pid2
    try {
        $h2 = [IntPtr]::Zero
        for ($i = 0; $i -lt 50; $i++) {
            if ($p2.HasExited) { break }
            $h2 = [Win32Chaos15]::FindMainWindowForPid($pid2)
            if ($h2 -ne [IntPtr]::Zero) { break }
            Start-Sleep -Milliseconds 50
        }
        if ($h2 -ne [IntPtr]::Zero) {
            Start-Sleep -Milliseconds $delay
            [void][Win32Chaos15]::PostMessageW($h2, [Win32Chaos15]::WM_CLOSE, [IntPtr]::Zero, [IntPtr]::Zero)
            $p2.WaitForExit(5000) | Out-Null
        }
    } finally {
        if (-not $p2.HasExited) {
            Stop-Process -Id $pid2 -Force -ErrorAction SilentlyContinue
            $p2.WaitForExit(2000) | Out-Null
        }
    }
    if (Test-Path $log2) {
        $crash = Select-String -Path $log2 -Pattern "panic:|Segmentation fault|0xC0000005|0x80000003"
        Test-Assert -Condition (-not $crash) -Message "$testName - no crash on close-after-${delay}ms"
    }
}

Write-Host "PASS: $testName" -ForegroundColor Green

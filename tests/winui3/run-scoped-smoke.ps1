<#
.SYNOPSIS
Diff-driven WinUI3 UIA smoke test router for pre-push and local verification.

.DESCRIPTION
Inspects changed files against the push base (default: fork/main..HEAD) and
selects only the WinUI3 UIA integration tests affected by those files, instead
of running the entire 15-test suite on every push. Broad/core changes (App.zig,
Surface.zig, xaml/*, renderer/*, build.zig, or unclassified files) safely fall
back to the full suite.

Set GHOSTTY_UIA_FULL=1 or pass -Full to force the full suite.
Pass -ChangedFiles a,b -DryRun to unit-test routing without launching Ghostty.
#>
param(
    [string]$BaseRef = "",
    [string]$ExePath = "",
    [switch]$SkipBuild,
    [switch]$Full,
    [switch]$DryRun,
    [string[]]$ChangedFiles
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

function Resolve-ChangedFiles([string]$baseRefArg) {
    $repoRoot = (Resolve-Path (Join-Path $PSScriptRoot "..\..")).Path
    Push-Location $repoRoot
    try {
        $base = $baseRefArg
        if (-not $base) {
            foreach ($cand in @("fork/main", "@{u}", "origin/main", "HEAD~1")) {
                $null = git rev-parse --verify --quiet $cand 2>$null
                if ($LASTEXITCODE -eq 0) { $base = $cand; break }
            }
        }
        $files = @()
        if ($base) {
            $out = git diff --name-only "$base..HEAD" 2>$null
            if ($LASTEXITCODE -eq 0 -and $out) {
                $files = @($out | ForEach-Object { $_.Trim() } | Where-Object { $_ })
            }
        }
        if ($files.Count -eq 0) {
            $out = git diff --name-only HEAD 2>$null
            if ($LASTEXITCODE -eq 0 -and $out) {
                $files = @($out | ForEach-Object { $_.Trim() } | Where-Object { $_ })
            }
        }
        return ,$files
    } finally {
        Pop-Location
    }
}

function Select-UiaTests([string[]]$files) {
    if ($env:GHOSTTY_UIA_FULL -eq "1") {
        return @{ Mode = "full"; Reason = "GHOSTTY_UIA_FULL=1"; Tests = @() }
    }
    if (-not $files -or $files.Count -eq 0) {
        return @{ Mode = "skip"; Reason = "no changed files detected"; Tests = @() }
    }

    $selected = [System.Collections.Generic.List[string]]::new()
    $add = {
        param([string[]]$names)
        foreach ($n in $names) {
            if (-not $selected.Contains($n)) { $selected.Add($n) }
        }
    }

    foreach ($raw in $files) {
        $f = ($raw -replace '\\', '/').Trim()
        if (-not $f) { continue }

        # 1. Docs / notes / CI / markdown only -> no UIA needed
        if ($f -match '^(docs|notes|\.github)/' -or $f -match '\.md$' -or $f -eq '.gitignore') {
            continue
        }

        # 2. Broad/core files -> safe fallback to full suite
        if ($f -match '^src/apprt/winui3/(App|Surface|com|com_generated|com_native|winrt|event_handlers|os)\.zig$' -or
            $f -match '^xaml/' -or
            $f -match '^src/renderer/' -or
            $f -match '^build\.zig' -or
            $f -eq 'build-winui3.sh' -or
            $f -eq 'tests/winui3/run-all-tests.ps1' -or
            $f -eq 'tests/winui3/test-helpers.psm1') {
            return @{ Mode = "full"; Reason = "core change ($f)"; Tests = @() }
        }

        # 3. Tab slot / external GPU surface / WebView2 slot
        if ($f -match '^src/apprt/winui3/(tab_slot|surface_d3d|native_interop|web_cdp_winrt)\.zig$') {
            & $add @("phase1-ghost-demo-smoke", "phase2-session-detect", "phase2-send-show-roundtrip")
            continue
        }

        # 4. Control plane / deckpilot
        if ($f -match '^src/apprt/winui3/control_plane\.zig$' -or $f -match '^vendor/deckpilot/') {
            & $add @("phase1-ghost-demo-smoke", "phase2-session-detect", "phase2-send-show-roundtrip", "phase3-ascii-input", "phase3-input-tab-routing")
            continue
        }

        # 5. Window chrome / drag bar / tab strip / window stacking
        if ($f -match '^src/apprt/winui3/(nonclient_island_window|island_window|tabview_runtime)\.zig$') {
            & $add @("phase1-ghost-demo-smoke", "test-02c-drag-bar", "test-03-window-ops", "test-11-window-stack", "test-14-tab-strip-width")
            continue
        }

        # 6. IME
        if ($f -match 'ime') {
            & $add @("phase1-ghost-demo-smoke", "test-02b-ime-overlay")
            continue
        }

        # 7. Split view
        if ($f -match 'split_view' -or $f -eq 'tests/winui3/test-12-split-view.ps1') {
            & $add @("test-12-split-view")
            continue
        }

        # 8. Session restore
        if ($f -match 'session_restore|restore' -or $f -eq 'tests/winui3/test-13-restart-restore.ps1') {
            & $add @("test-13-restart-restore")
            continue
        }

        # 9. Hook / router plumbing itself -> minimal startup + CP smoke
        if ($f -eq 'lefthook.yml' -or $f -eq 'tests/winui3/run-scoped-smoke.ps1' -or $f -eq 'tests/winui3/test-scoped-smoke-router.ps1') {
            & $add @("phase1-ghost-demo-smoke", "phase2-session-detect")
            continue
        }

        # 10. Specific numbered UIA test script (test-02b-..., test-11-..., etc.)
        if ($f -match '^tests/winui3/(test-[0-9][^/]*)\.ps1$') {
            & $add @($Matches[1])
            continue
        }

        # 11. Other tools / lint scripts -> skip UIA
        if ($f -match '^tools/' -or $f -match '^scripts/') {
            continue
        }

        # 12. Anything else (unknown code path) -> safe fallback to full suite
        return @{ Mode = "full"; Reason = "unclassified change ($f)"; Tests = @() }
    }

    if ($selected.Count -eq 0) {
        return @{ Mode = "skip"; Reason = "docs/tooling changes only"; Tests = @() }
    }
    return @{ Mode = "scoped"; Reason = "matched $($files.Count) changed file(s)"; Tests = $selected.ToArray() }
}

$files = if ($ChangedFiles) {
    @($ChangedFiles | ForEach-Object { $_ -split "," } | ForEach-Object { $_.Trim() } | Where-Object { $_ })
} else {
    Resolve-ChangedFiles $BaseRef
}

$plan = if ($Full) {
    @{ Mode = "full"; Reason = "-Full requested"; Tests = @() }
} else {
    Select-UiaTests $files
}

if ($DryRun) {
    $testsStr = if ($plan.Tests.Count -gt 0) { $plan.Tests -join "," } else { "" }
    Write-Output "MODE=$($plan.Mode)|REASON=$($plan.Reason)|TESTS=$testsStr"
    exit 0
}

Write-Host "[uia-smoke] mode=$($plan.Mode) ($($plan.Reason))" -ForegroundColor Cyan

if ($plan.Mode -eq "skip") {
    Write-Host "[uia-smoke] skipping UIA smoke (no runtime WinUI3 changes)." -ForegroundColor Green
    exit 0
}

$runner = Join-Path $PSScriptRoot "run-all-tests.ps1"
$argsList = @("-NoProfile", "-File", $runner)
if ($ExePath) { $argsList += @("-ExePath", $ExePath) }
if ($SkipBuild) { $argsList += "-SkipBuild" }
if ($plan.Mode -eq "scoped") {
    $onlyArg = $plan.Tests -join ","
    Write-Host "[uia-smoke] selected tests: $onlyArg" -ForegroundColor Cyan
    $argsList += @("-Only", $onlyArg)
}

& pwsh @argsList
exit $LASTEXITCODE

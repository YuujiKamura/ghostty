# Unit tests for diff-driven UIA smoke router (run-scoped-smoke.ps1)
$ErrorActionPreference = 'Stop'
$router = Join-Path $PSScriptRoot "run-scoped-smoke.ps1"

function Assert-Route([string]$files, [string]$expectMode, [string]$expectContains = "") {
    $out = (& pwsh -NoProfile -File $router -DryRun -ChangedFiles $files | Out-String).Trim()
    if ($out -notmatch "^MODE=$expectMode\|") {
        throw "FAIL [$files]: expected MODE=$expectMode, got: $out"
    }
    if ($expectContains -and ($out -notmatch [regex]::Escape($expectContains))) {
        throw "FAIL [$files]: expected '$expectContains' in: $out"
    }
    Write-Host "  PASS: [$files] -> $out" -ForegroundColor Green
}

Assert-Route "docs/winui3-known-good-apis.md" "skip"
Assert-Route "src/apprt/winui3/tab_slot.zig,src/apprt/winui3/surface_d3d.zig" "scoped" "phase1-ghost-demo-smoke"
Assert-Route "src/apprt/winui3/control_plane.zig" "scoped" "phase3-input-tab-routing"
Assert-Route "src/apprt/winui3/nonclient_island_window.zig" "scoped" "test-14-tab-strip-width"
Assert-Route "tests/winui3/test-12-split-view.ps1" "scoped" "test-12-split-view"
Assert-Route "lefthook.yml,tests/winui3/run-scoped-smoke.ps1" "scoped" "phase1-ghost-demo-smoke"
Assert-Route "src/apprt/winui3/App.zig" "full"
Assert-Route "src/apprt/winui3/tab_slot.zig,xaml/TabViewRoot.xaml" "full"

Write-Host "All router tests passed." -ForegroundColor Green

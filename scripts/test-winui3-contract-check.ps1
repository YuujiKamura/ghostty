# Exercise both modes without needing Zig or a real reference project.
$ErrorActionPreference = 'Stop'
$checker = Join-Path $PSScriptRoot 'winui3-contract-check.ps1'
$root = Join-Path ([IO.Path]::GetTempPath()) ("ghostty-contract-" + [guid]::NewGuid())
$repo = Join-Path $root 'repo'
$ref = Join-Path $root 'ref'
$report = Join-Path $root 'report.md'
$contract = Join-Path $root 'contract.json'

function Test-ContractResult([int]$Expected, [string]$Pattern, [string[]]$Options = @()) {
    $log = pwsh -NoProfile -File $checker -RepoRoot $repo -ContractPath $contract -OutReport $report @Options 2>&1
    if ($LASTEXITCODE -ne $Expected -or (Get-Content -Raw $report) -notmatch $Pattern) {
        throw "Expected exit $Expected and $Pattern. Output was $log"
    }
}

New-Item -ItemType Directory -Path $repo, $ref | Out-Null
try {
    Set-Content $contract '{"required_artifact_filenames":["app.dll"],"artifact_paths":{"app.dll":"app.dll"},"required_reference_filenames":["App.winmd"]}'
    Set-Content "$repo/app.dll" 'fixture'
    Test-ContractResult 0 'Reference comparison skipped'
    if (Test-Path "$repo/tmp/winui3-artifact-diff.md") { throw 'Unexpected diff' }
    Set-Content "$ref/Other.winmd" 'fixture'
    Test-ContractResult 1 '\[FAIL\] artifact-reference' @('-RefRoot', $ref)
    Set-Content "$ref/App.winmd" 'fixture'
    Test-ContractResult 0 '\[PASS\] artifact-reference' @('-RefRoot', $ref)
    if (!(Test-Path "$repo/tmp/winui3-artifact-diff.md")) { throw 'Missing diff' }
    Rename-Item "$repo/app.dll" 'other.dll'
    Test-ContractResult 1 '\[FAIL\] artifact-target'
    $log = pwsh -NoProfile -File $checker -RepoRoot $repo -ContractPath $contract -RefRoot "$root/missing" 2>&1
    if ($LASTEXITCODE -eq 0 -or "$log" -notmatch 'RefRoot not found') { throw "Unexpected result $log" }
    Write-Host 'PASS: 5 contract scenarios'
} finally {
    if ((Resolve-Path -LiteralPath $root).Path -eq $root -and (Split-Path $root -Leaf) -match '^ghostty-contract-[0-9a-f-]{36}$') {
        Remove-Item -LiteralPath $root -Recurse -Force
    }
}

<#
.SYNOPSIS
    Lightweight verification tests for RC-Scripts PowerShell utilities.
#>

$ErrorActionPreference = "Stop"

$repoRoot    = Split-Path -Parent $PSScriptRoot
$locScript   = Join-Path $repoRoot "Powershell\file-management\CheckLinesOfCode.ps1"
$lintScript  = Join-Path $repoRoot "Powershell\cli\Google-AntiGravity\Invoke-RepoLinter.ps1"
$dailyScript = Join-Path $repoRoot "Powershell\cli\Google-AntiGravity\Run-PonytailDailyAudit.ps1"

$passed = 0
$failed = 0

function Assert-True {
    param (
        [bool]$Condition,
        [string]$Name
    )
    if ($Condition) {
        Write-Host "[PASS] $Name" -ForegroundColor Green
        $script:passed++
    }
    else {
        Write-Host "[FAIL] $Name" -ForegroundColor Red
        $script:failed++
    }
}

$tempRoot = Join-Path $env:TEMP ("rc_scripts_test_" + [guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $tempRoot -Force | Out-Null

try {
    # 1. CheckLinesOfCode: empty directory with -PassThru -Detailed emits 0 items
    $emptyDir = Join-Path $tempRoot "empty"
    New-Item -ItemType Directory -Path $emptyDir -Force | Out-Null
    $emptyOut = @(& $locScript -Path $emptyDir -PassThru -Detailed)
    Assert-True ($emptyOut.Count -eq 0) "CheckLinesOfCode -PassThru -Detailed on empty dir emits 0 items"

    # 2. CheckLinesOfCode: accurate counts and -MaxDepth 0
    $locDir = Join-Path $tempRoot "loc"
    $subDir = Join-Path $locDir "sub"
    New-Item -ItemType Directory -Path $subDir -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $locDir "a.ps1") -Value @("`$x = 1", "", "`$y = 2") -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $subDir "b.ps1") -Value @("`$z = 3") -Encoding UTF8

    $summaryAll = @(& $locScript -Path $locDir -PassThru)
    Assert-True ($summaryAll.Count -eq 1 -and $summaryAll[0].Files -eq 2 -and $summaryAll[0].TotalLines -eq 4 -and $summaryAll[0].BlankLines -eq 1 -and $summaryAll[0].NonEmptyLines -eq 3) "CheckLinesOfCode counts recursive files accurately"

    $summaryDepth0 = @(& $locScript -Path $locDir -MaxDepth 0 -PassThru)
    Assert-True ($summaryDepth0.Count -eq 1 -and $summaryDepth0[0].Files -eq 1 -and $summaryDepth0[0].TotalLines -eq 3) "CheckLinesOfCode -MaxDepth 0 skips subdirectories"

    # 3. Invoke-RepoLinter: passes on RC-Scripts
    & $lintScript -RepoPath $repoRoot -CheckOnly | Out-Null
    Assert-True ($LASTEXITCODE -eq 0) "Invoke-RepoLinter -CheckOnly passes on RC-Scripts"

    # 4. Invoke-RepoLinter: detects PowerShell syntax error
    $badRepo = Join-Path $tempRoot "bad_ps"
    New-Item -ItemType Directory -Path $badRepo -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $badRepo "broken.ps1") -Value "function Broken { param( " -Encoding UTF8
    & $lintScript -RepoPath $badRepo -CheckOnly 2>&1 | Out-Null
    Assert-True ($LASTEXITCODE -ne 0) "Invoke-RepoLinter -CheckOnly fails on PowerShell syntax error"

    # 5. Run-PonytailDailyAudit: DryRun on parent directory targeting RC-Scripts
    $parentDir = Split-Path -Parent $repoRoot
    $tempLog   = Join-Path $tempRoot "dryrun.log"
    $tempState = Join-Path $tempRoot "state.json"
    & $dailyScript -BaseDirectory $parentDir -Folders "RC-Scripts" -DryRun -Force -LogFile $tempLog -StateFile $tempState | Out-Null
    Assert-True ($LASTEXITCODE -eq 0 -and -not (Test-Path -LiteralPath $tempState)) "Run-PonytailDailyAudit -DryRun exits 0 without writing state"
}
finally {
    if (Test-Path -LiteralPath $tempRoot) {
        Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Write-Host ""
Write-Host "Summary: $passed passed, $failed failed." -ForegroundColor Cyan
if ($failed -gt 0) { exit 1 }
exit 0

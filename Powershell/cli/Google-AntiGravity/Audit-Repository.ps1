<#
.SYNOPSIS
    Runs Antigravity CLI (/ponytail:ponytail-audit and auto-fix) followed by a post-audit linter pass.

.DESCRIPTION
    Invoked inside each Windows Terminal tab opened by Run-PonytailDailyAudit.ps1.
    Navigates to the repository directory, runs agy with the ponytail audit prompt,
    and then invokes Invoke-RepoLinter.ps1 to verify and fix any linter errors (e.g., Pyright/Pylance).

.PARAMETER RepoPath
    Path to the repository to audit.

.PARAMETER SkipLint
    Skips the post-audit linter verification and fix pass.

.PARAMETER LintOnly
    Skips /ponytail:ponytail-audit and runs only the post-audit linter pass.

.PARAMETER NonInteractive
    Runs Phase 1 (ponytail-audit) in non-interactive print mode (-p) so the entire
    audit + lint pipeline executes unattended.

.PARAMETER MaxLintIterations
    Maximum number of linter-fix iterations to run in Phase 2. Defaults to 3.
#>

[CmdletBinding()]
param (
    [Parameter(Mandatory = $true)]
    [string]$RepoPath,

    [switch]$SkipLint,

    [switch]$LintOnly,

    [switch]$NonInteractive,

    [int]$MaxLintIterations = 3
)

# The folder path must exist for function to run.
if (-not (Test-Path -LiteralPath $RepoPath -PathType Container)) { Write-Host "Error: Repository path '$RepoPath' does not exist or is not a directory." -ForegroundColor Red; exit 1 }
$repoItem = Get-Item -LiteralPath $RepoPath
$repoName = $repoItem.Name
Set-Location -LiteralPath $repoItem.FullName

# UI
$host.UI.RawUI.WindowTitle = "Ponytail Audit: $repoName"
Write-Host "=================================================================" -ForegroundColor Cyan
Write-Host "  Repository : $repoName" -ForegroundColor Green
Write-Host "  Path       : $($repoItem.FullName)" -ForegroundColor DarkGray
Write-Host "  Task       : /ponytail:ponytail-audit + Auto-Fix Findings" -ForegroundColor Yellow
Write-Host "=================================================================" -ForegroundColor Cyan
Write-Host ""

# Locate Antigravity CLI (agy)
$scriptDir = $PSScriptRoot
if (-not $scriptDir -and $MyInvocation.MyCommand.Definition) { $scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Definition }
$commonScript = Join-Path $scriptDir "PonytailAuditCommon.ps1"
if (-not (Test-Path -LiteralPath $commonScript)) { Write-Host "FATAL: Shared helper script '$commonScript' was not found." -ForegroundColor Red; exit 1 }
. $commonScript

$agyPath = Resolve-AgyExecutable
if (-not $agyPath) { Write-Host "FATAL: Antigravity CLI ('agy.exe') was not found." -ForegroundColor Red; exit 1 }

$logFilePath = Join-Path $scriptDir "daily_audit.log"

$pipelineFailed = $false

if (-not $LintOnly) {
    $prompt = "/ponytail:ponytail-audit, then continue with fixing what ponytail:ponytail-audit finds within the audit itself."

    Write-Host "Launching Antigravity CLI with prompt:" -ForegroundColor Cyan
    Write-Host "  $prompt" -ForegroundColor White
    Write-Host ""
    Write-Host "Auto-approving permissions with --dangerously-skip-permissions..." -ForegroundColor DarkGray
    Write-Host "-----------------------------------------------------------------" -ForegroundColor DarkGray

    if ($NonInteractive) {
        & "$agyPath" -p $prompt --dangerously-skip-permissions
    }
    else {
        & "$agyPath" -i="$prompt" --dangerously-skip-permissions
    }
    if ($LASTEXITCODE -ne 0) {
        Write-Host "WARN: Antigravity CLI exited with code $LASTEXITCODE." -ForegroundColor Yellow
        $pipelineFailed = $true
    }
}
else {
    Write-Host "'-LintOnly' enabled: Skipping /ponytail:ponytail-audit phase." -ForegroundColor Yellow
}

if (-not $SkipLint) {
    $lintScript = Join-Path $scriptDir "Invoke-RepoLinter.ps1"
    if (-not (Test-Path -LiteralPath $lintScript)) {
        Write-Host "WARN: Post-audit linter script '$lintScript' was not found. Skipping lint phase." -ForegroundColor Yellow
    }
    else {
        & $lintScript -RepoPath $repoItem.FullName -MaxIterations $MaxLintIterations -AgyPath $agyPath -LogFile $logFilePath
        if ($LASTEXITCODE -ne 0) {
            Write-Host "ERROR: Post-audit linter exited with code $LASTEXITCODE." -ForegroundColor Red
            $pipelineFailed = $true
        }
    }
}
else {
    Write-Host "'-SkipLint' enabled: Skipping post-audit linter phase." -ForegroundColor Yellow
}

Write-Host ""
Write-Host "=================================================================" -ForegroundColor Cyan
if ($pipelineFailed) {
    Write-Host "  Audit Pipeline Failed for: $repoName" -ForegroundColor Red
    Write-Host "=================================================================" -ForegroundColor Cyan
    exit 1
}
Write-Host "  Completed Audit Pipeline for: $repoName" -ForegroundColor Green
Write-Host "=================================================================" -ForegroundColor Cyan

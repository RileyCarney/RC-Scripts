<#
.SYNOPSIS
    Runs Antigravity CLI (/ponytail:ponytail-audit and auto-fix) for a specific repository.

.DESCRIPTION
    Invoked inside each Windows Terminal tab opened by Run-PonytailDailyAudit.ps1.
    Navigates to the repository directory, displays a header, and starts agy in interactive
    mode with the audit prompt and auto-approved permissions.

.PARAMETER RepoPath
    Path to the repository to audit.
#>

[CmdletBinding()]
param (
    [Parameter(Mandatory = $true)]
    [string]$RepoPath
)

# The folder path must exist for function to run.
if (-not (Test-Path -LiteralPath $RepoPath)) { Write-Host "Error: Repository path '$RepoPath' does not exist." -ForegroundColor Red; return }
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
$agyPath = $null
$agyCmd = Get-Command "agy.exe" -ErrorAction SilentlyContinue
if ($agyCmd) { $agyPath = $agyCmd.Source } 
elseif (Test-Path "$env:LOCALAPPDATA\agy\bin\agy.exe") { $agyPath = "$env:LOCALAPPDATA\agy\bin\agy.exe" }

if (-not $agyPath -or -not (Test-Path -LiteralPath $agyPath)) { Write-Host "FATAL: Antigravity CLI ('agy.exe') was not found." -ForegroundColor Red; return }
$prompt = "/ponytail:ponytail-audit, then continue with fixing what ponytail:ponytail-audit finds within the audit itself."

Write-Host "Launching Antigravity CLI with prompt:" -ForegroundColor Cyan
Write-Host "  $prompt" -ForegroundColor White
Write-Host ""
Write-Host "Auto-approving permissions with --dangerously-skip-permissions..." -ForegroundColor DarkGray
Write-Host "-----------------------------------------------------------------" -ForegroundColor DarkGray

& "$agyPath" -i="$prompt" --dangerously-skip-permissions

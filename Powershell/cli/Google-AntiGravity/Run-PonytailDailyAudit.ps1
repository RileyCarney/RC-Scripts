<#
.SYNOPSIS
    Runs Antigravity CLI (/ponytail:ponytail-audit + auto-fix) for all repositories in D:\Programming
    in dedicated Windows Terminal tabs (Manual / On-Demand Execution).

.DESCRIPTION
    Scans D:\Programming for all Git repositories, opens a dedicated Windows Terminal window,
    and creates a tab for each repository running:
    agy -i="/ponytail:ponytail-audit, then continue with fixing what ponytail:ponytail-audit finds within the audit itself." --dangerously-skip-permissions

    Automatic startup/background execution has been disabled. To run audits manually,
    execute this script interactively or with -Force.

.PARAMETER BaseDirectory
    Root directory containing repositories. Defaults to the current working directory.

.PARAMETER MinIntervalHours
    Minimum hours required between executions. Defaults to 24.

.PARAMETER Force
    Bypasses interval and confirmation checks, running the audit immediately.

.PARAMETER DryRun
    Scans repositories and logs the planned actions without launching Windows Terminal.

.PARAMETER Folders
    Optional list of specific repository folder names within BaseDirectory to audit.

.PARAMETER All
    Audits all discovered repositories without prompting for folder selection.

.PARAMETER SkipLint
    Skips the post-audit linter verification and auto-fix pass.

.PARAMETER LintOnly
    Skips /ponytail:ponytail-audit and runs only the post-audit linter pass.

.PARAMETER NonInteractive
    Runs /ponytail:ponytail-audit in non-interactive print mode (-p) so the audit
    and post-audit linter pass complete unattended without waiting for user input.

.PARAMETER MaxLintIterations
    Maximum number of linter-fix cycles per repository. Defaults to 3.
#>

[CmdletBinding()]
param (
    [string]$BaseDirectory = (Get-Location).Path,
    [double]$MinIntervalHours = 24.0,
    [switch]$Force,
    [switch]$DryRun,
    [string[]]$Folders = @(),
    [switch]$All,
    [string]$StateFile = "",
    [string]$LogFile = "",
    [switch]$SkipLint,
    [switch]$LintOnly,
    [switch]$NonInteractive,
    [int]$MaxLintIterations = 3
)

# ---------------------------------------------------------
# Resolve Script Directory and File Paths (PS 5.1 and 7 compatible)
# ---------------------------------------------------------
$scriptDir = $PSScriptRoot
if (-not $scriptDir -and $MyInvocation.MyCommand.Definition) { $scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Definition }
if (-not $scriptDir) { $scriptDir = (Get-Location).Path }
if (-not $StateFile) { $StateFile = Join-Path $scriptDir "last_run.json" }
if (-not $LogFile) { $LogFile = Join-Path $scriptDir "daily_audit.log" }
if ([string]::IsNullOrWhiteSpace($BaseDirectory)) { $BaseDirectory = (Get-Location).Path }

# ---------------------------------------------------------
# Logging Helper
# ---------------------------------------------------------
function Write-Log {
    param (
        [string]$Message,
        [ValidateSet("INFO", "WARN", "ERROR", "SUCCESS")]
        [string]$Level = "INFO"
    )
    $timestamp = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
    $logEntry  = "[$timestamp] [$Level] $Message"
    if ([Environment]::UserInteractive) {
        switch ($Level) { "INFO"    { Write-Host $logEntry -ForegroundColor Cyan }
                          "WARN"    { Write-Host $logEntry -ForegroundColor Yellow }
                          "ERROR"   { Write-Host $logEntry -ForegroundColor Red }
                          "SUCCESS" { Write-Host $logEntry -ForegroundColor Green } } }

    # Append to log file
    try { Add-Content -Path $LogFile -Value $logEntry -ErrorAction SilentlyContinue } 
    catch {}
}

Write-Log "---------------------------------------------------------"
Write-Log "Ponytail Audit initiated (Manual / On-Demand Mode)."

# Step 1: Check 24-hour throttle interval
$shouldRun = $false
$nowUtc    = (Get-Date).ToUniversalTime()

if ($Force) {
 Write-Log "'-Force' parameter detected. Bypassing 24-hour check." "INFO"
 $shouldRun = $true } 
elseif (Test-Path -LiteralPath $StateFile) {
 try { $stateRaw = Get-Content -LiteralPath $StateFile `
                                 -Raw `
                                 -ErrorAction Stop
         $state = $stateRaw | ConvertFrom-Json -ErrorAction Stop
     
     if ($state.last_run_utc) { $lastRunUtc   = ([DateTime]$state.last_run_utc).ToUniversalTime()
                                 $elapsedHours = ($nowUtc - $lastRunUtc).TotalHours
 
                                 Write-Log "Last run was at $($lastRunUtc.ToString('yyyy-MM-dd HH:mm:ss')) UTC ($([Math]::Round($elapsedHours, 2)) hours ago)." "INFO"
                                 if ($elapsedHours -ge $MinIntervalHours) { Write-Log "Elapsed time ($([Math]::Round($elapsedHours, 2)) hrs) >= threshold ($MinIntervalHours hrs). Proceeding with audit." "SUCCESS"
                                                                     $shouldRun = $true } 
                                 else { $remainingHours = [Math]::Round($MinIntervalHours - $elapsedHours, 2)
                                 Write-Log "Less than $MinIntervalHours hours have passed ($remainingHours hours remaining). Skipping execution." "INFO"
                                 exit 0 } } 
     else { Write-Log "State file exists but contains no 'last_run_utc'. Proceeding with first run." "WARN"
             $shouldRun = $true } } 
 catch { Write-Log "Error reading state file: $_. Proceeding with execution." "WARN"
         $shouldRun = $true } } 
else {
 Write-Log "No prior state file found at '$StateFile'. This is the initial run." "INFO"
 $shouldRun = $true
}
if (-not $shouldRun) { exit 0 }

# Step 2: Validate Environment & Tool Paths
# 1. Audit Worker Script & Post-Audit Linter Script
$auditScript = Join-Path $scriptDir "Audit-Repository.ps1"
if (-not (Test-Path -LiteralPath $auditScript)) { 
 Write-Log "FATAL: Worker script '$auditScript' does not exist." "ERROR"
exit 1 }

if (-not $SkipLint) {
    $lintScript = Join-Path $scriptDir "Invoke-RepoLinter.ps1"
    if (-not (Test-Path -LiteralPath $lintScript)) {
        Write-Log "FATAL: Post-audit linter script '$lintScript' does not exist (pass -SkipLint to bypass)." "ERROR"
        exit 1
    }
    Write-Log "Located Post-Audit Linter: $lintScript" "INFO"
}

# 2. Antigravity CLI (agy)
$agyPath = $null
$agyCmd  = Get-Command "agy.exe" -ErrorAction SilentlyContinue
if ($agyCmd) { $agyPath = $agyCmd.Source } 
elseif (Test-Path "$env:LOCALAPPDATA\agy\bin\agy.exe") { $agyPath = "$env:LOCALAPPDATA\agy\bin\agy.exe" }

if (-not $agyPath -or -not (Test-Path -LiteralPath $agyPath)) {
 Write-Log "FATAL: Antigravity CLI ('agy.exe') was not found in PATH or at '$env:LOCALAPPDATA\agy\bin\agy.exe'." "ERROR"
 exit 1 }
Write-Log "Located Antigravity CLI: $agyPath" "INFO"

# 3. Windows Terminal (wt.exe)
$wtPath = $null
$wtCmd  = Get-Command "wt.exe" -ErrorAction SilentlyContinue
if ($wtCmd) { $wtPath = $wtCmd.Source } 
elseif (Test-Path "$env:LOCALAPPDATA\Microsoft\WindowsApps\wt.exe") { $wtPath = "$env:LOCALAPPDATA\Microsoft\WindowsApps\wt.exe" }

if (-not $wtPath -or -not (Test-Path -LiteralPath $wtPath)) {
 Write-Log "FATAL: Windows Terminal ('wt.exe') was not found." "ERROR"
 exit 1 }
Write-Log "Located Windows Terminal: $wtPath" "INFO"

# 4. Preferred PowerShell shell (pwsh.exe or powershell.exe)
$shellPath = $null
$pwshCmd   = Get-Command "pwsh.exe" -ErrorAction SilentlyContinue
if ($pwshCmd) { $shellPath = $pwshCmd.Source } 
else { $shellPath = "$env:WINDIR\System32\WindowsPowerShell\v1.0\powershell.exe" }
Write-Log "Using shell: $shellPath" "INFO"

# Step 3: Scan the base directory for Repositories
if (-not (Test-Path -LiteralPath $BaseDirectory)) {
    Write-Log "FATAL: Target directory '$BaseDirectory' does not exist." "ERROR"
    exit 1
}

Write-Log "Scanning '$BaseDirectory' for Git repositories..." "INFO"

# Exclude directories that are not projects or shouldn't be audited
$excludeNames = @("node_modules", ".git", ".agents", ".deepcode", "geminiScripts", ".cache")
$allDirs = Get-ChildItem -LiteralPath $BaseDirectory `
                         -Directory `
                         -ErrorAction SilentlyContinue
$repositories = @()

foreach ($dir in $allDirs) {
 if ($excludeNames -contains $dir.Name) { continue }
 $gitDir = Join-Path $dir.FullName ".git"
 if (Test-Path -LiteralPath $gitDir) { $repositories += $dir } }

if ($repositories.Count -eq 0) {
 Write-Log "No Git repositories found inside '$BaseDirectory'." "WARN"
 exit 0 }

Write-Log "Found $($repositories.Count) repositories in '$BaseDirectory':" "INFO"
foreach ($repo in $repositories) {
 Write-Log "  -> $($repo.Name) ($($repo.FullName))" "INFO" }

function Select-TargetRepositories {
    param (
        [Parameter(Mandatory = $true)]
        [array]$Repositories,
        [Parameter(Mandatory = $true)]
        [string]$BaseDirectory
    )

    Write-Host ""
    Write-Host "Available Git repositories in '$BaseDirectory':" -ForegroundColor Cyan
    for ($i = 0; $i -lt $Repositories.Count; $i++) {
        Write-Host ("  [{0}] {1}" -f ($i + 1), $Repositories[$i].Name) -ForegroundColor White
    }
    Write-Host ""

    while ($true) {
        $selection = Read-Host "Select folders to audit (e.g. 1,3-5, folder names, 'all' [default: all], or 'q' to cancel)"
        $trimmed = if ($null -eq $selection) { "" } else { $selection.Trim() }

        if ([string]::IsNullOrWhiteSpace($trimmed) -or `
            $trimmed -match "^(?i)(all|a)$") { return ,$Repositories }
        if ($trimmed -match "^(?i)(q|quit|cancel)$") { return $null }

        $selectedIndices = New-Object System.Collections.Generic.HashSet[int]
        $invalidTokens   = @()
        $tokens          = $trimmed -split "," | 
                            ForEach-Object { $_.Trim() } | 
                            Where-Object   { $_ -ne "" }

        if ($tokens.Count -eq 0) {
         Write-Host "No selection entered. Try again, press Enter for all, or 'q' to cancel." -ForegroundColor Yellow
         continue }

        foreach ($token in $tokens) {
            if ($token -match "^(\d+)\s*-\s*(\d+)$") {
                $start = [int]$Matches[1]
                $end = [int]$Matches[2]
                if ($start -lt 1                   -or `
                    $end   -gt $Repositories.Count -or `
                    $start -gt $end) {
                 $invalidTokens += $token } 
                else {
                 for ($idx = $start; $idx -le $end; $idx++) { 
                    [void]$selectedIndices.Add($idx - 1) } } } 
            elseif ($token -match "^\d+$") {
                $idx = [int]$token
                if ($idx -lt 1 -or $idx -gt $Repositories.Count) { $invalidTokens += $token } 
                else { [void]$selectedIndices.Add($idx - 1) } } 
            else {
                $matched = $false
                for ($i = 0; $i -lt $Repositories.Count; $i++) {
                    if ($Repositories[$i].Name -ieq $token) {
                     [void]$selectedIndices.Add($i); $matched = $true; break } }
                if (-not $matched) { $invalidTokens += $token } }
        }

        if ($invalidTokens.Count -gt 0) {
         Write-Host "Invalid selection(s): $($invalidTokens -join ', '). Valid range is 1-$($Repositories.Count) or exact folder names." -ForegroundColor Yellow
         continue }

        $result = @()
        for ($i = 0; $i -lt $Repositories.Count; $i++) {
            if ($selectedIndices.Contains($i)) { $result += $Repositories[$i] } }
        
            if ($result.Count -eq 0) {
         Write-Host "No repositories matched your selection. Try again." -ForegroundColor Yellow
         continue }

        return ,$result
    }
}

# ---------------------------------------------------------
# Step 3.5: Select Target Folders (Optional Filter)
# ---------------------------------------------------------
if ($Folders.Count -gt 0) {
    $requestedNames = @($Folders | 
                            ForEach-Object { $_ -split "," } | 
                            ForEach-Object { $_.Trim() } | 
                            Where-Object   { $_ -ne "" })
    $filtered     = @()
    $matchedNames = New-Object System.Collections.Generic.HashSet[string] ([System.StringComparer]::OrdinalIgnoreCase)

    foreach ($repo in $repositories) {
        foreach ($req in $requestedNames) {
            if ($repo.Name -ieq $req) {
             $filtered += $repo
             [void]$matchedNames.Add($req)
             break } } }

    foreach ($req in $requestedNames) {
        if (-not $matchedNames.Contains($req)) {
         Write-Log "Requested folder '$req' was not found as a Git repository in '$BaseDirectory'." "WARN" } }

    if ($filtered.Count -eq 0) {
     Write-Log "None of the requested folders matched a Git repository in '$BaseDirectory'. Exiting." "ERROR"
     exit 1 }

    $repositories = $filtered
    Write-Log "Selected $($repositories.Count) repository/repositories via -Folders: $(($repositories | ForEach-Object { $_.Name }) -join ', ')" "INFO"
} 
elseif (-not $All    -and `
        -not $DryRun -and `
        [Environment]::UserInteractive) {
    $selected = Select-TargetRepositories -Repositories  $repositories `
                                          -BaseDirectory $BaseDirectory
    if ($null -eq $selected) {  Write-Log "Execution cancelled by user during folder selection." "INFO"; exit 0 }
    $repositories = @($selected)
    Write-Log "User selected $($repositories.Count) repository/repositories: $(($repositories | 
                                                                                    ForEach-Object { $_.Name }) -join ', ')" "INFO"
}

# ---------------------------------------------------------
# Safeguard: Prevent Automatic / Background Execution
# ---------------------------------------------------------
if (-not $DryRun -and -not $Force) {
    if (-not [Environment]::UserInteractive) {
        Write-Log "Automatic execution is disabled. Run interactively or supply -Force." "WARN"; exit 0
    }

    Write-Host ""
    Write-Host "Ready to audit $($repositories.Count) Git repository/repositories in '$BaseDirectory'." -ForegroundColor Cyan
    $confirm = Read-Host "Automatic run is disabled. Launch Windows Terminal with $($repositories.Count) tabs now? [y/N]"
    if ($confirm -notmatch "^[Yy]$") { Write-Log "Execution cancelled by user." "INFO"; exit 0 }
}

# ---------------------------------------------------------
# Step 4: Build Windows Terminal Commands
# ---------------------------------------------------------
$windowTitle = "PonytailDailyAudit"

# We open all repositories in a single dedicated Windows Terminal window using named window -w PonytailDailyAudit
# Construct the argument list for Windows Terminal
function Format-ProcessArg {
    param ([string]$Value)
    if ($Value -match '[\s";]') {
        return '"' + ($Value -replace '"', '\"') + '"'
    }
    return $Value
}

$wtArgs = @("-w", (Format-ProcessArg $windowTitle))
$first  = $true

foreach ($repo in $repositories) {
    if (-not $first) { $wtArgs += ";"; $wtArgs += "new-tab" } 
    else { $first = $false }

    $repoDir  = $repo.FullName
    $repoName = $repo.Name
    $wtArgs += "-d";                $wtArgs += (Format-ProcessArg $repoDir)
    $wtArgs += "--title";           $wtArgs += (Format-ProcessArg $repoName)
    $wtArgs += (Format-ProcessArg $shellPath)
    $wtArgs += "-NoExit"
    $wtArgs += "-ExecutionPolicy";  $wtArgs += "Bypass"
    $wtArgs += "-File";             $wtArgs += (Format-ProcessArg $auditScript)
    $wtArgs += "-RepoPath";         $wtArgs += (Format-ProcessArg $repoDir)
    if ($SkipLint)       { $wtArgs += "-SkipLint" }
    if ($LintOnly)       { $wtArgs += "-LintOnly" }
    if ($NonInteractive) { $wtArgs += "-NonInteractive" }
    if ($MaxLintIterations -ne 3) {
        $wtArgs += "-MaxLintIterations"; $wtArgs += [string]$MaxLintIterations
    }
}

# ---------------------------------------------------------
# Step 5: Execute or DryRun
# ---------------------------------------------------------
if ($DryRun) {
    Write-Log "[DryRun] Would execute Windows Terminal with $($repositories.Count) tabs." "INFO"
    Write-Log "[DryRun] Window Name: $windowTitle" "INFO"
    Write-Log "[DryRun] Script Target: $auditScript" "INFO"
    Write-Log "[DryRun] Post-Audit Linting: $(if ($SkipLint) { 'Disabled (-SkipLint)' } else { "Enabled (MaxLintIterations=$MaxLintIterations, LintOnly=$LintOnly)" })" "INFO"
    Write-Log "[DryRun] Repositories ($($repositories.Count)): $(($repositories | 
                                                                    ForEach-Object { $_.Name }) -join ', ')" "INFO"
} 
else {
    Write-Log "Launching Windows Terminal with $($repositories.Count) tabs in window '$windowTitle'..." "INFO"
    try { $proc = Start-Process -FilePath     $wtPath `
                                -ArgumentList $wtArgs `
                                -PassThru
          Write-Log "Windows Terminal launched successfully (Process ID: $($proc.Id))." "SUCCESS" } 
    catch { Write-Log "Failed to launch Windows Terminal: $_" "ERROR"; exit 1 }

    # ---------------------------------------------------------
    # Step 6: Update State File (last_run.json)
    # ---------------------------------------------------------
    $stateData = [ordered]@{ last_run_utc         = $nowUtc.ToString("o")
                             last_run_local       = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
                             total_repositories   = $repositories.Count
                             repositories         = @($repositories | ForEach-Object { $_.Name })
                             status               = "success" }

    try { $stateJson = $stateData | ConvertTo-Json -Depth 3
          Set-Content -LiteralPath $StateFile `
                      -Value $stateJson `
                      -Force
          Write-Log "Updated state file at '$StateFile'." "SUCCESS" } 
    catch { Write-Log "Failed to write state file: $_" "WARN" }
}

Write-Log "Daily Audit Startup check completed successfully." "SUCCESS"
Write-Log "---------------------------------------------------------"

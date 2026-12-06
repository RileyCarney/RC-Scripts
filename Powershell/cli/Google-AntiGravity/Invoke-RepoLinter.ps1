<#
.SYNOPSIS
    Runs language-appropriate linters on a repository and invokes Antigravity CLI to fix errors.

.DESCRIPTION
    Post-audit verification worker invoked after /ponytail:ponytail-audit completes.
    Detects project languages/toolchains in RepoPath, runs available linters
    (Pyright/Pylance and Ruff for Python, PowerShell AST + PSScriptAnalyzer,
    TypeScript/ESLint for Node, Cargo for Rust, Go vet for Go), and if errors are
    found, invokes agy.exe in non-interactive print mode (-p) to fix them, then
    re-verifies up to MaxIterations times.

.PARAMETER RepoPath
    Path to the repository to lint and fix.

.PARAMETER MaxIterations
    Maximum number of linter-fix cycles to attempt. Defaults to 3.

.PARAMETER AgyPath
    Optional path to agy.exe. Auto-discovered if omitted.

.PARAMETER CheckOnly
    Runs all detected linters and reports findings without invoking agy.exe to fix them.

.PARAMETER LogFile
    Optional path to a log file for appending structured linter results.
#>

[CmdletBinding()]
param (
    [Parameter(Mandatory = $true)]
    [string]$RepoPath,

    [int]$MaxIterations = 3,

    [string]$AgyPath = "",

    [switch]$CheckOnly,

    [string]$LogFile = ""
)

$ErrorActionPreference = "Continue"
if ($MaxIterations -lt 1) { $MaxIterations = 1 }

function Write-LintLog {
    param (
        [string]$Message,
        [ValidateSet("INFO", "WARN", "ERROR", "SUCCESS")]
        [string]$Level = "INFO"
    )
    $timestamp = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
    $entry = "[$timestamp] [$Level] [Linter] $Message"

    switch ($Level) {
        "INFO"    { Write-Host $entry -ForegroundColor Cyan }
        "WARN"    { Write-Host $entry -ForegroundColor Yellow }
        "ERROR"   { Write-Host $entry -ForegroundColor Red }
        "SUCCESS" { Write-Host $entry -ForegroundColor Green }
    }

    if (-not [string]::IsNullOrWhiteSpace($LogFile)) {
        try { Add-Content -Path $LogFile -Value $entry -ErrorAction SilentlyContinue } catch {}
    }
}

function Resolve-AgyExecutable {
    param ([string]$PreferredPath)

    if (-not [string]::IsNullOrWhiteSpace($PreferredPath) -and (Test-Path -LiteralPath $PreferredPath)) {
        return $PreferredPath
    }
    $cmd = Get-Command "agy.exe" -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }

    $fallback = Join-Path $env:LOCALAPPDATA "agy\bin\agy.exe"
    if (Test-Path -LiteralPath $fallback) { return $fallback }

    return $null
}

function Get-RepoFilesByExtension {
    param (
        [string]$RootPath,
        [string[]]$Extensions
    )

    $excludedDirs = @(".git", ".venv", "venv", ".env", "node_modules", "__pycache__", ".mypy_cache", ".pytest_cache", "dist", "build", "target")
    $results = New-Object System.Collections.Generic.List[System.IO.FileInfo]

    $stack = New-Object System.Collections.Generic.Stack[string]
    $stack.Push($RootPath)

    while ($stack.Count -gt 0) {
        $current = $stack.Pop()
        try {
            foreach ($file in [System.IO.Directory]::GetFiles($current)) {
                $ext = [System.IO.Path]::GetExtension($file)
                if ($Extensions -contains $ext.ToLowerInvariant()) {
                    $results.Add([System.IO.FileInfo]::new($file))
                }
            }
            foreach ($subDir in [System.IO.Directory]::GetDirectories($current)) {
                $dirName = [System.IO.Path]::GetFileName($subDir)
                if ($excludedDirs -notcontains $dirName) {
                    $stack.Push($subDir)
                }
            }
        }
        catch {
            # Skip inaccessible directories
        }
    }

    return $results.ToArray()
}

function New-DiagnosticItem {
    param (
        [string]$File,
        [int]$Line = 0,
        [int]$Column = 0,
        [string]$Severity = "error",
        [string]$Rule = "",
        [string]$Message = ""
    )
    return [PSCustomObject]@{
        File     = $File
        Line     = $Line
        Column   = $Column
        Severity = $Severity
        Rule     = $Rule
        Message  = $Message
    }
}

function New-LinterResult {
    param (
        [string]$Linter,
        [string]$Language,
        [string]$Command,
        [int]$ErrorCount = 0,
        [int]$WarningCount = 0,
        [array]$Diagnostics = @()
    )
    return [PSCustomObject]@{
        Linter       = $Linter
        Language     = $Language
        Command      = $Command
        ErrorCount   = $ErrorCount
        WarningCount = $WarningCount
        Diagnostics  = $Diagnostics
    }
}

function Find-PythonVenvInterpreter {
    param ([string]$RootPath)

    $candidates = @(
        (Join-Path (Join-Path $RootPath ".venv") "Scripts\python.exe"),
        (Join-Path (Join-Path $RootPath "venv")  "Scripts\python.exe"),
        (Join-Path (Join-Path $RootPath ".env")  "Scripts\python.exe")
    )
    foreach ($candidate in $candidates) {
        if (Test-Path -LiteralPath $candidate) {
            return $candidate
        }
    }
    return $null
}

function Invoke-PythonLinters {
    param ([string]$RootPath)

    $results = @()
    $pyFiles = Get-RepoFilesByExtension -RootPath $RootPath -Extensions @(".py")
    if ($pyFiles.Count -eq 0) { return $results }

    $venvPython = Find-PythonVenvInterpreter -RootPath $RootPath

    # 1. Pyright (Pylance engine)
    $pyrightPath = $null
    $localPyright = Join-Path (Join-Path $RootPath ".venv") "Scripts\pyright.exe"
    if (Test-Path -LiteralPath $localPyright) {
        $pyrightPath = $localPyright
    }
    else {
        $pyrightCmd = Get-Command "pyright" -ErrorAction SilentlyContinue
        if ($pyrightCmd) { $pyrightPath = $pyrightCmd.Source }
    }

    if ($pyrightPath) {
        $pyrightArgs = @("--outputjson")
        if ($venvPython) {
            $pyrightArgs += "--pythonpath"
            $pyrightArgs += $venvPython
        }
        $pyrightArgs += $RootPath

        $cmdDisplay = "pyright $($pyrightArgs -join ' ')"
        $rawOut = (& $pyrightPath @pyrightArgs 2>&1 | Out-String)
        $exitCode = $LASTEXITCODE

        $diags = New-Object System.Collections.Generic.List[object]
        $errCount = 0
        $warnCount = 0

        try {
            $jsonStart = $rawOut.IndexOf("{")
            if ($jsonStart -ge 0) {
                $parsed = $rawOut.Substring($jsonStart) | ConvertFrom-Json -ErrorAction Stop
                if ($null -ne $parsed.generalDiagnostics) {
                    foreach ($d in $parsed.generalDiagnostics) {
                        $lineNum = if ($d.range -and $d.range.start) { [int]$d.range.start.line + 1 } else { 0 }
                        $colNum  = if ($d.range -and $d.range.start) { [int]$d.range.start.character + 1 } else { 0 }
                        $sev     = if ($d.severity) { [string]$d.severity } else { "error" }
                        $rule    = if ($d.rule) { [string]$d.rule } else { "pyright" }
                        $diags.Add((New-DiagnosticItem -File ([string]$d.file) -Line $lineNum -Column $colNum -Severity $sev -Rule $rule -Message ([string]$d.message)))
                    }
                }
                if ($null -ne $parsed.summary) {
                    $errCount  = [int]$parsed.summary.errorCount
                    $warnCount = [int]$parsed.summary.warningCount
                }
                else {
                    $errCount = ($diags | Where-Object { $_.Severity -eq "error" }).Count
                }
            }
            elseif ($exitCode -ne 0) {
                $errCount = 1
                $diags.Add((New-DiagnosticItem -File $RootPath -Severity "error" -Rule "pyright-exec" -Message $rawOut.Trim()))
            }
        }
        catch {
            if ($exitCode -ne 0) {
                $errCount = 1
                $diags.Add((New-DiagnosticItem -File $RootPath -Severity "error" -Rule "pyright-parse" -Message "Pyright exited with code $exitCode. Output: $($rawOut.Trim())"))
            }
        }

        $results += New-LinterResult -Linter "Pyright (Pylance)" -Language "Python" -Command $cmdDisplay -ErrorCount $errCount -WarningCount $warnCount -Diagnostics $diags.ToArray()
    }
    else {
        Write-LintLog "Python files detected, but 'pyright' was not found in PATH or .venv." "WARN"
    }

    # 2. Ruff (if installed)
    $ruffCmd = Get-Command "ruff" -ErrorAction SilentlyContinue
    if ($ruffCmd) {
        $rawRuff = (& $ruffCmd.Source "check" "--output-format" "json" $RootPath 2>&1 | Out-String)
        $ruffExit = $LASTEXITCODE
        $diags = New-Object System.Collections.Generic.List[object]
        $errCount = 0

        try {
            $arrStart = $rawRuff.IndexOf("[")
            if ($arrStart -ge 0) {
                $items = $rawRuff.Substring($arrStart) | ConvertFrom-Json -ErrorAction Stop
                foreach ($item in $items) {
                    $lineNum = if ($item.location) { [int]$item.location.row } else { 0 }
                    $colNum  = if ($item.location) { [int]$item.location.column } else { 0 }
                    $diags.Add((New-DiagnosticItem -File ([string]$item.filename) -Line $lineNum -Column $colNum -Severity "error" -Rule ([string]$item.code) -Message ([string]$item.message)))
                }
                $errCount = $diags.Count
            }
            elseif ($ruffExit -ne 0) {
                $errCount = 1
                $diags.Add((New-DiagnosticItem -File $RootPath -Severity "error" -Rule "ruff-exec" -Message $rawRuff.Trim()))
            }
        }
        catch {
            if ($ruffExit -ne 0) {
                $errCount = 1
                $diags.Add((New-DiagnosticItem -File $RootPath -Severity "error" -Rule "ruff-parse" -Message $rawRuff.Trim()))
            }
        }

        $results += New-LinterResult -Linter "Ruff" -Language "Python" -Command "ruff check $RootPath" -ErrorCount $errCount -WarningCount 0 -Diagnostics $diags.ToArray()
    }

    return $results
}

function Invoke-PowerShellLinters {
    param ([string]$RootPath)

    $results = @()
    $psFiles = Get-RepoFilesByExtension -RootPath $RootPath -Extensions @(".ps1", ".psm1", ".psd1")
    if ($psFiles.Count -eq 0) { return $results }

    # 1. Built-in PowerShell AST Syntax Parser
    $astDiags = New-Object System.Collections.Generic.List[object]
    foreach ($file in $psFiles) {
        $tokens = $null
        $parseErrors = $null
        [void][System.Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$tokens, [ref]$parseErrors)
        if ($parseErrors -and $parseErrors.Count -gt 0) {
            foreach ($pe in $parseErrors) {
                $astDiags.Add((New-DiagnosticItem -File $file.FullName -Line ([int]$pe.Extent.StartLineNumber) -Column ([int]$pe.Extent.StartColumnNumber) -Severity "error" -Rule ([string]$pe.ErrorId) -Message ([string]$pe.Message)))
            }
        }
    }
    $results += New-LinterResult -Linter "PowerShell AST Parser" -Language "PowerShell" -Command "[Parser]::ParseFile(...)" -ErrorCount $astDiags.Count -WarningCount 0 -Diagnostics $astDiags.ToArray()

    # 2. PSScriptAnalyzer (if installed)
    if (Get-Module -ListAvailable -Name "PSScriptAnalyzer") {
        Import-Module PSScriptAnalyzer -ErrorAction SilentlyContinue
        $psaDiags = New-Object System.Collections.Generic.List[object]
        $errCount = 0
        $warnCount = 0
        foreach ($file in $psFiles) {
            $findings = Invoke-ScriptAnalyzer -Path $file.FullName -Severity Error, Warning -ErrorAction SilentlyContinue
            foreach ($f in $findings) {
                $sev = ([string]$f.Severity).ToLowerInvariant()
                if ($sev -eq "error") { $errCount++ } else { $warnCount++ }
                $psaDiags.Add((New-DiagnosticItem -File $file.FullName -Line ([int]$f.Line) -Column ([int]$f.Column) -Severity $sev -Rule ([string]$f.RuleName) -Message ([string]$f.Message)))
            }
        }
        $results += New-LinterResult -Linter "PSScriptAnalyzer" -Language "PowerShell" -Command "Invoke-ScriptAnalyzer -Severity Error,Warning" -ErrorCount $errCount -WarningCount $warnCount -Diagnostics $psaDiags.ToArray()
    }

    return $results
}

function Invoke-NodeLinters {
    param ([string]$RootPath)

    $results = @()
    $pkgJson = Join-Path $RootPath "package.json"
    if (-not (Test-Path -LiteralPath $pkgJson)) { return $results }

    # 1. TypeScript compiler check
    $tsConfig = Join-Path $RootPath "tsconfig.json"
    if (Test-Path -LiteralPath $tsConfig) {
        $localTsc = Join-Path $RootPath "node_modules\.bin\tsc.cmd"
        $tscExe = if (Test-Path -LiteralPath $localTsc) { $localTsc } else { (Get-Command "tsc" -ErrorAction SilentlyContinue).Source }
        if ($tscExe) {
            $rawTsc = (& $tscExe "--noEmit" "--pretty" "false" 2>&1 | Out-String)
            $tscExit = $LASTEXITCODE
            $diags = New-Object System.Collections.Generic.List[object]
            if ($tscExit -ne 0) {
                foreach ($line in ($rawTsc -split "`r?`n")) {
                    if ($line -match "^(.+?)\((\d+),(\d+)\):\s+(error|warning)\s+(TS\d+):\s+(.+)$") {
                        $diags.Add((New-DiagnosticItem -File $Matches[1] -Line ([int]$Matches[2]) -Column ([int]$Matches[3]) -Severity $Matches[4] -Rule $Matches[5] -Message $Matches[6]))
                    }
                }
                if ($diags.Count -eq 0) {
                    $diags.Add((New-DiagnosticItem -File $RootPath -Severity "error" -Rule "tsc" -Message $rawTsc.Trim()))
                }
            }
            $results += New-LinterResult -Linter "TypeScript (tsc)" -Language "TypeScript" -Command "tsc --noEmit" -ErrorCount $diags.Count -WarningCount 0 -Diagnostics $diags.ToArray()
        }
    }

    # 2. ESLint (only if locally installed in node_modules)
    $localEslint = Join-Path $RootPath "node_modules\.bin\eslint.cmd"
    if (Test-Path -LiteralPath $localEslint) {
        $rawEslint = (& $localEslint "--format" "json" "." 2>&1 | Out-String)
        $eslintExit = $LASTEXITCODE
        $diags = New-Object System.Collections.Generic.List[object]
        $errCount = 0
        $warnCount = 0
        try {
            $arrStart = $rawEslint.IndexOf("[")
            if ($arrStart -ge 0) {
                $files = $rawEslint.Substring($arrStart) | ConvertFrom-Json -ErrorAction Stop
                foreach ($f in $files) {
                    $errCount  += [int]$f.errorCount
                    $warnCount += [int]$f.warningCount
                    foreach ($m in $f.messages) {
                        $sev = if ([int]$m.severity -eq 2) { "error" } else { "warning" }
                        $diags.Add((New-DiagnosticItem -File ([string]$f.filePath) -Line ([int]$m.line) -Column ([int]$m.column) -Severity $sev -Rule ([string]$m.ruleId) -Message ([string]$m.message)))
                    }
                }
            }
            elseif ($eslintExit -gt 1) {
                $errCount = 1
                $diags.Add((New-DiagnosticItem -File $RootPath -Severity "error" -Rule "eslint-exec" -Message $rawEslint.Trim()))
            }
        }
        catch {
            if ($eslintExit -ne 0) {
                $errCount = 1
                $diags.Add((New-DiagnosticItem -File $RootPath -Severity "error" -Rule "eslint-parse" -Message $rawEslint.Trim()))
            }
        }
        $results += New-LinterResult -Linter "ESLint" -Language "JavaScript/TypeScript" -Command "eslint --format json ." -ErrorCount $errCount -WarningCount $warnCount -Diagnostics $diags.ToArray()
    }

    return $results
}

function Invoke-RustLinter {
    param ([string]$RootPath)

    $results = @()
    $cargoToml = Join-Path $RootPath "Cargo.toml"
    if (-not (Test-Path -LiteralPath $cargoToml)) { return $results }

    $cargoCmd = Get-Command "cargo" -ErrorAction SilentlyContinue
    if (-not $cargoCmd) { return $results }

    $rawCargo = (& $cargoCmd.Source "check" "--message-format=short" 2>&1 | Out-String)
    $cargoExit = $LASTEXITCODE
    $diags = New-Object System.Collections.Generic.List[object]
    if ($cargoExit -ne 0) {
        foreach ($line in ($rawCargo -split "`r?`n")) {
            if ($line -match "^(.+?):(\d+):(\d+):\s+error(\[[^\]]+\])?:\s+(.+)$") {
                $rule = if ($Matches[4]) { $Matches[4] } else { "rustc" }
                $diags.Add((New-DiagnosticItem -File $Matches[1] -Line ([int]$Matches[2]) -Column ([int]$Matches[3]) -Severity "error" -Rule $rule -Message $Matches[5]))
            }
        }
        if ($diags.Count -eq 0) {
            $diags.Add((New-DiagnosticItem -File $RootPath -Severity "error" -Rule "cargo-check" -Message $rawCargo.Trim()))
        }
    }
    $results += New-LinterResult -Linter "Cargo Check" -Language "Rust" -Command "cargo check --message-format=short" -ErrorCount $diags.Count -WarningCount 0 -Diagnostics $diags.ToArray()

    return $results
}

function Invoke-GoLinter {
    param ([string]$RootPath)

    $results = @()
    $goMod = Join-Path $RootPath "go.mod"
    if (-not (Test-Path -LiteralPath $goMod)) { return $results }

    $goCmd = Get-Command "go" -ErrorAction SilentlyContinue
    if (-not $goCmd) { return $results }

    $rawGo = (& $goCmd.Source "vet" "./..." 2>&1 | Out-String)
    $goExit = $LASTEXITCODE
    $diags = New-Object System.Collections.Generic.List[object]
    if ($goExit -ne 0) {
        foreach ($line in ($rawGo -split "`r?`n")) {
            if ($line -match "^(.+?):(\d+):(\d+):\s+(.+)$") {
                $diags.Add((New-DiagnosticItem -File $Matches[1] -Line ([int]$Matches[2]) -Column ([int]$Matches[3]) -Severity "error" -Rule "go-vet" -Message $Matches[4]))
            }
        }
        if ($diags.Count -eq 0) {
            $diags.Add((New-DiagnosticItem -File $RootPath -Severity "error" -Rule "go-vet" -Message $rawGo.Trim()))
        }
    }
    $results += New-LinterResult -Linter "Go Vet" -Language "Go" -Command "go vet ./..." -ErrorCount $diags.Count -WarningCount 0 -Diagnostics $diags.ToArray()

    return $results
}

function Invoke-AllDetectedLinters {
    param ([string]$RootPath)

    $allResults = @()
    Push-Location -LiteralPath $RootPath
    try {
        $allResults += Invoke-PythonLinters     -RootPath $RootPath
        $allResults += Invoke-PowerShellLinters -RootPath $RootPath
        $allResults += Invoke-NodeLinters       -RootPath $RootPath
        $allResults += Invoke-RustLinter        -RootPath $RootPath
        $allResults += Invoke-GoLinter          -RootPath $RootPath
    }
    finally {
        Pop-Location
    }
    return $allResults
}

function Format-LinterReport {
    param ([array]$Results)

    $sb = New-Object System.Text.StringBuilder
    foreach ($res in $Results) {
        [void]$sb.AppendLine("=== $($res.Linter) ($($res.Language)) | Errors: $($res.ErrorCount) | Warnings: $($res.WarningCount) ===")
        [void]$sb.AppendLine("Command: $($res.Command)")
        foreach ($d in ($res.Diagnostics | Where-Object { $_.Severity -eq "error" })) {
            [void]$sb.AppendLine("  [$($d.Severity)] $($d.File):$($d.Line):$($d.Column) [$($d.Rule)] $($d.Message)")
        }
        [void]$sb.AppendLine("")
    }
    return $sb.ToString()
}

# ---------------------------------------------------------
# Main Execution
# ---------------------------------------------------------
if (-not (Test-Path -LiteralPath $RepoPath)) {
    Write-LintLog "Repository path '$RepoPath' does not exist." "ERROR"
    exit 1
}

$repoItem = Get-Item -LiteralPath $RepoPath
$repoFull = $repoItem.FullName
$repoName = $repoItem.Name

Write-Host ""
Write-Host "=================================================================" -ForegroundColor Magenta
Write-Host "  Post-Audit Linter : $repoName" -ForegroundColor Green
Write-Host "  Path              : $repoFull" -ForegroundColor DarkGray
Write-Host "  Max Iterations    : $MaxIterations" -ForegroundColor DarkGray
Write-Host "=================================================================" -ForegroundColor Magenta

$results = Invoke-AllDetectedLinters -RootPath $repoFull
if ($results.Count -eq 0) {
    Write-LintLog "No supported linters or source files detected in '$repoName'. Skipping lint pass." "INFO"
    exit 0
}

foreach ($r in $results) {
    $level = if ($r.ErrorCount -gt 0) { "ERROR" } elseif ($r.WarningCount -gt 0) { "WARN" } else { "SUCCESS" }
    Write-LintLog "$($r.Linter): $($r.ErrorCount) error(s), $($r.WarningCount) warning(s)." $level
}

$totalErrors = ($results | Measure-Object -Property ErrorCount -Sum).Sum
if ($totalErrors -eq 0) {
    Write-LintLog "All linter checks passed with 0 errors in '$repoName'." "SUCCESS"
    exit 0
}

if ($CheckOnly) {
    Write-Host ""
    Write-Host (Format-LinterReport -Results $results) -ForegroundColor Yellow
    Write-LintLog "CheckOnly enabled: $totalErrors error(s) found in '$repoName'." "ERROR"
    exit 1
}

$resolvedAgy = Resolve-AgyExecutable -PreferredPath $AgyPath
if (-not $resolvedAgy) {
    Write-LintLog "FATAL: Antigravity CLI ('agy.exe') not found; cannot auto-fix $totalErrors linter error(s)." "ERROR"
    exit 1
}

$tempReportPath = Join-Path $env:TEMP ("ponytail_lint_{0}_{1}.txt" -f ($repoName -replace '[^a-zA-Z0-9_-]', '_'), $PID)

try {
    for ($iter = 1; $iter -le $MaxIterations; $iter++) {
        Write-LintLog "Fix iteration $iter/$MaxIterations for '$repoName' ($totalErrors error(s) remaining)..." "INFO"

        $reportText = Format-LinterReport -Results $results
        Set-Content -LiteralPath $tempReportPath -Value $reportText -Encoding UTF8 -Force

        # Keep inline summary compact to stay well below Windows command-line limits
        $inlinePreview = ($results | ForEach-Object {
            if ($_.ErrorCount -gt 0) {
                "$($_.Linter) ($($_.ErrorCount) errors) -> run: $($_.Command)"
            }
        } | Where-Object { $_ }) -join "; "

        $fixPrompt = "Post-audit linter check found $totalErrors error(s) in repository '$repoFull' ($inlinePreview). " +
                     "Read the full diagnostic report at '$tempReportPath' and fix ALL reported linter errors cleanly without breaking existing functionality. " +
                     "Re-run the linter command(s) listed in the report to verify 0 errors remain."

        Push-Location -LiteralPath $repoFull
        try {
            & $resolvedAgy -p $fixPrompt --dangerously-skip-permissions
        }
        finally {
            Pop-Location
        }

        $results = Invoke-AllDetectedLinters -RootPath $repoFull
        foreach ($r in $results) {
            $level = if ($r.ErrorCount -gt 0) { "ERROR" } elseif ($r.WarningCount -gt 0) { "WARN" } else { "SUCCESS" }
            Write-LintLog "After iteration ${iter} - $($r.Linter): $($r.ErrorCount) error(s), $($r.WarningCount) warning(s)." $level
        }

        $totalErrors = ($results | Measure-Object -Property ErrorCount -Sum).Sum
        if ($totalErrors -eq 0) {
            Write-LintLog "All linter errors resolved after $iter iteration(s) in '$repoName'!" "SUCCESS"
            exit 0
        }
    }

    Write-LintLog "Reached MaxIterations ($MaxIterations) in '$repoName' with $totalErrors error(s) still remaining." "ERROR"
    exit 1
}
finally {
    if (Test-Path -LiteralPath $tempReportPath) {
        Remove-Item -LiteralPath $tempReportPath -Force -ErrorAction SilentlyContinue
    }
}

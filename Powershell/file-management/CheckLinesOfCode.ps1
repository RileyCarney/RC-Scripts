<#
.SYNOPSIS
    Recursively counts lines of code grouped by file extension within a directory.

.DESCRIPTION
    Scans a target directory and its subdirectories for files matching a configurable
    set of code file extensions, counting total, non-empty, and blank lines per file
    and aggregating the totals by extension.

    Folder recursion is executed concurrently using a PowerShell RunspacePool that
    processes at most MaxConcurrentFolders folders at a time on the system (default: 5).
    Both concurrency and maximum recursion depth are configurable.

.PARAMETER Path
    Root directory to scan. Defaults to the current working directory.

.PARAMETER MaxConcurrentFolders
    Maximum number of folders to process concurrently at any given time on the system.
    Valid range: 1 to 64. Defaults to 5.

.PARAMETER MaxDepth
    Maximum subdirectory recursion depth relative to Path.
    Use -1 for unlimited recursion depth (default), or 0 to scan only the root folder.

.PARAMETER Extensions
    List of code file extensions to include (with or without leading dots, case-insensitive).
    Defaults to a comprehensive set of common programming, scripting, markup, and config extensions.

.PARAMETER ExcludeDirectories
    Directory names to skip during recursion (case-insensitive).
    Defaults to common VCS, dependency, build, and cache folders (e.g., .git, node_modules, .venv).

.PARAMETER Detailed
    Displays a per-file line count breakdown in addition to the per-extension summary.

.PARAMETER IncludeHidden
    Includes files and directories marked with the Hidden filesystem attribute.

.PARAMETER PassThru
    Suppresses formatted console output and emits structured PSCustomObject records to the pipeline
    (per-extension summary objects, or per-file objects when combined with -Detailed).

.EXAMPLE
    .\CheckLinesOfCode.ps1 -Path "D:\Programming\MyProject"
    Scans MyProject recursively, processing up to 5 folders at a time, and prints a line-count summary by extension.

.EXAMPLE
    .\CheckLinesOfCode.ps1 -Path "." -MaxConcurrentFolders 8 -MaxDepth 4 -Detailed
    Scans the current directory up to 4 levels deep with up to 8 concurrent folder workers and shows per-file counts.

.EXAMPLE
    .\CheckLinesOfCode.ps1 -Path "D:\Repo" -Extensions ".ps1", ".py", ".ts" -PassThru | Export-Csv loc.csv -NoTypeInformation
    Counts lines only for PowerShell, Python, and TypeScript files and exports the results to CSV.
#>

[CmdletBinding()]
param (
    [Parameter(Position = 0)]
    [string]$Path = (Get-Location).Path,

    [Parameter()]
    [Alias("MaxFoldersAtATime", "ThrottleLimit")]
    [ValidateRange(1, 64)]
    [int]$MaxConcurrentFolders = 5,

    [Parameter()]
    [ValidateRange(-1, [int]::MaxValue)]
    [int]$MaxDepth = -1,

    [Parameter()]
    [string[]]$Extensions = @(
        ".ps1", ".psm1", ".psd1",
        ".py", ".pyi", ".pyw",
        ".js", ".jsx", ".mjs", ".cjs",
        ".ts", ".tsx", ".mts", ".cts",
        ".cs", ".csx", ".vb", ".fs", ".fsx",
        ".java", ".kt", ".kts", ".scala", ".groovy", ".gradle",
        ".c", ".h", ".cpp", ".hpp", ".cc", ".hh", ".cxx", ".hxx",
        ".go", ".rs", ".rb", ".php", ".swift", ".m", ".mm", ".dart",
        ".r", ".jl", ".lua", ".pl", ".pm",
        ".sh", ".bash", ".zsh", ".fish", ".bat", ".cmd",
        ".sql", ".graphql", ".gql", ".proto",
        ".html", ".htm", ".css", ".scss", ".sass", ".less", ".vue", ".svelte",
        ".xml", ".json", ".yaml", ".yml", ".toml", ".ini",
        ".tf", ".hcl", ".cmake", ".dockerfile",
        ".ex", ".exs", ".erl", ".hs", ".clj", ".cljs", ".ml", ".mli",
        ".zig", ".nim", ".sol", ".asm", ".s", ".v", ".sv", ".vhd", ".vhdl"
    ),

    [Parameter()]
    [string[]]$ExcludeDirectories = @(
        ".git", ".hg", ".svn",
        "node_modules", ".venv", "venv", ".env", "__pycache__",
        ".mypy_cache", ".pytest_cache", ".ruff_cache", ".cache",
        "bin", "obj", "dist", "build", "target", "out",
        ".vs", ".vscode", ".idea", ".next", ".nuxt"
    ),

    [Parameter()]
    [switch]$Detailed,

    [Parameter()]
    [switch]$IncludeHidden,

    [Parameter()]
    [switch]$PassThru
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

function New-NormalizedExtensionSet {
    param (
        [string[]]$RawExtensions
    )

    $set = New-Object "System.Collections.Generic.HashSet[string]" ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($ext in $RawExtensions) {
        if ([string]::IsNullOrWhiteSpace($ext)) { continue }
        $normalized = $ext.Trim().ToLowerInvariant()
        if (-not $normalized.StartsWith(".")) {
            $normalized = "." + $normalized
        }
        [void]$set.Add($normalized)
    }
    return ,$set
}

function New-ExcludedDirectorySet {
    param (
        [string[]]$DirectoryNames
    )

    $set = New-Object "System.Collections.Generic.HashSet[string]" ([System.StringComparer]::OrdinalIgnoreCase)
    if ($null -ne $DirectoryNames) {
        foreach ($name in $DirectoryNames) {
            if (-not [string]::IsNullOrWhiteSpace($name)) {
                [void]$set.Add($name.Trim())
            }
        }
    }
    return ,$set
}

function Get-RelativeDisplayPath {
    param (
        [string]$RootPath,
        [string]$FullPath
    )

    $trimmedRoot = $RootPath.TrimEnd("\", "/")
    if ($FullPath.StartsWith($trimmedRoot, [System.StringComparison]::OrdinalIgnoreCase)) {
        $rel = $FullPath.Substring($trimmedRoot.Length).TrimStart("\", "/")
        if (-not [string]::IsNullOrEmpty($rel)) {
            return $rel
        }
    }
    return $FullPath
}

function Invoke-FolderLineCountScan {
    param (
        [string]$RootPath,
        [int]$ConcurrencyLimit,
        [int]$DepthLimit,
        [System.Collections.Generic.HashSet[string]]$ExtensionSet,
        [System.Collections.Generic.HashSet[string]]$ExcludeDirSet,
        [bool]$AllowHidden
    )

    # Worker scriptblock executed per folder inside the bounded RunspacePool.
    $scanFolderScript = {
        param (
            [string]$FolderPath,
            [int]$CurrentDepth,
            [int]$MaxDepthLimit,
            [System.Collections.Generic.HashSet[string]]$TargetExtensions,
            [System.Collections.Generic.HashSet[string]]$SkippedDirs,
            [bool]$ScanHidden
        )

        $fileRecords = New-Object System.Collections.Generic.List[object]
        $childDirs   = New-Object System.Collections.Generic.List[object]
        $scanErrors  = New-Object System.Collections.Generic.List[string]

        # 1. Scan files directly inside this folder
        try {
            foreach ($filePath in [System.IO.Directory]::EnumerateFiles($FolderPath)) {
                try {
                    if (-not $ScanHidden) {
                        $fileAttrs = [System.IO.File]::GetAttributes($filePath)
                        if (($fileAttrs -band [System.IO.FileAttributes]::Hidden) -ne 0) {
                            continue
                        }
                    }

                    $ext = [System.IO.Path]::GetExtension($filePath)
                    if ([string]::IsNullOrEmpty($ext) -or (-not $TargetExtensions.Contains($ext))) {
                        continue
                    }

                    $totalLines    = 0
                    $nonEmptyLines = 0
                    $blankLines    = 0

                    $reader = [System.IO.StreamReader]::new($filePath)
                    try {
                        while ($null -ne ($line = $reader.ReadLine())) {
                            $totalLines++
                            if ([string]::IsNullOrWhiteSpace($line)) {
                                $blankLines++
                            }
                            else {
                                $nonEmptyLines++
                            }
                        }
                    }
                    finally {
                        $reader.Dispose()
                    }

                    $fileRecords.Add([PSCustomObject]@{
                        FilePath      = $filePath
                        Extension     = $ext.ToLowerInvariant()
                        TotalLines    = $totalLines
                        NonEmptyLines = $nonEmptyLines
                        BlankLines    = $blankLines
                    })
                }
                catch {
                    $scanErrors.Add("File '$filePath': $($_.Exception.Message)")
                }
            }
        }
        catch {
            $scanErrors.Add("Directory files '$FolderPath': $($_.Exception.Message)")
        }

        # 2. Discover immediate child directories if within recursion depth limit
        if ($MaxDepthLimit -lt 0 -or $CurrentDepth -lt $MaxDepthLimit) {
            try {
                foreach ($subDir in [System.IO.Directory]::EnumerateDirectories($FolderPath)) {
                    try {
                        $dirAttrs = [System.IO.File]::GetAttributes($subDir)

                        # Skip symlinks/junctions to prevent infinite recursion cycles
                        if (($dirAttrs -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                            continue
                        }

                        if ((-not $ScanHidden) -and (($dirAttrs -band [System.IO.FileAttributes]::Hidden) -ne 0)) {
                            continue
                        }

                        $dirName = [System.IO.Path]::GetFileName($subDir)
                        if ($SkippedDirs.Contains($dirName)) {
                            continue
                        }

                        $childDirs.Add([PSCustomObject]@{
                            Path  = $subDir
                            Depth = ($CurrentDepth + 1)
                        })
                    }
                    catch {
                        $scanErrors.Add("Subdirectory '$subDir': $($_.Exception.Message)")
                    }
                }
            }
            catch {
                $scanErrors.Add("Directory listing '$FolderPath': $($_.Exception.Message)")
            }
        }

        return [PSCustomObject]@{
            FolderPath       = $FolderPath
            Files            = $fileRecords.ToArray()
            ChildDirectories = $childDirs.ToArray()
            Errors           = $scanErrors.ToArray()
        }
    }

    $allFiles        = New-Object System.Collections.Generic.List[object]
    $allErrors       = New-Object System.Collections.Generic.List[string]
    $pendingFolders  = New-Object System.Collections.Generic.Queue[object]
    $activeJobs      = New-Object System.Collections.Generic.List[object]
    $foldersScanned  = 0
    $peakConcurrency = 0

    $pendingFolders.Enqueue([PSCustomObject]@{
        Path  = $RootPath
        Depth = 0
    })

    $runspacePool = [System.Management.Automation.Runspaces.RunspaceFactory]::CreateRunspacePool(1, $ConcurrencyLimit)
    $runspacePool.ApartmentState = "MTA"
    $runspacePool.Open()

    try {
        while ($pendingFolders.Count -gt 0 -or $activeJobs.Count -gt 0) {
            # Dispatch up to ConcurrencyLimit folders concurrently
            while ($pendingFolders.Count -gt 0 -and $activeJobs.Count -lt $ConcurrencyLimit) {
                $nextFolder = $pendingFolders.Dequeue()

                $psInstance = [System.Management.Automation.PowerShell]::Create()
                $psInstance.RunspacePool = $runspacePool
                [void]$psInstance.AddScript($scanFolderScript)
                [void]$psInstance.AddArgument($nextFolder.Path)
                [void]$psInstance.AddArgument($nextFolder.Depth)
                [void]$psInstance.AddArgument($DepthLimit)
                [void]$psInstance.AddArgument($ExtensionSet)
                [void]$psInstance.AddArgument($ExcludeDirSet)
                [void]$psInstance.AddArgument($AllowHidden)

                $asyncHandle = $psInstance.BeginInvoke()
                $activeJobs.Add([PSCustomObject]@{
                    PowerShell = $psInstance
                    Handle     = $asyncHandle
                    FolderPath = $nextFolder.Path
                })

                if ($activeJobs.Count -gt $peakConcurrency) {
                    $peakConcurrency = $activeJobs.Count
                }
            }

            if ($activeJobs.Count -eq 0) {
                break
            }

            # Wait until at least one active folder worker finishes
            $waitHandles = New-Object System.Threading.WaitHandle[] $activeJobs.Count
            for ($i = 0; $i -lt $activeJobs.Count; $i++) {
                $waitHandles[$i] = $activeJobs[$i].Handle.AsyncWaitHandle
            }
            [void][System.Threading.WaitHandle]::WaitAny($waitHandles)

            # Drain all completed folder workers
            for ($i = $activeJobs.Count - 1; $i -ge 0; $i--) {
                $job = $activeJobs[$i]
                if (-not $job.Handle.IsCompleted) {
                    continue
                }

                try {
                    $output = $job.PowerShell.EndInvoke($job.Handle)
                    $foldersScanned++

                    foreach ($res in $output) {
                        if ($null -eq $res) { continue }

                        foreach ($fileRec in $res.Files) {
                            $allFiles.Add($fileRec)
                        }
                        foreach ($child in $res.ChildDirectories) {
                            $pendingFolders.Enqueue($child)
                        }
                        foreach ($errMsg in $res.Errors) {
                            $allErrors.Add($errMsg)
                        }
                    }
                }
                catch {
                    $allErrors.Add("Worker failed for '$($job.FolderPath)': $($_.Exception.Message)")
                }
                finally {
                    $job.PowerShell.Dispose()
                    $activeJobs.RemoveAt($i)
                }
            }
        }
    }
    finally {
        foreach ($remainingJob in $activeJobs) {
            try { $remainingJob.PowerShell.Stop() } catch {}
            try { $remainingJob.PowerShell.Dispose() } catch {}
        }
        $runspacePool.Close()
        $runspacePool.Dispose()
    }

    return [PSCustomObject]@{
        Files           = $allFiles.ToArray()
        Errors          = $allErrors.ToArray()
        FoldersScanned  = $foldersScanned
        PeakConcurrency = $peakConcurrency
    }
}

function ConvertTo-ExtensionSummary {
    param (
        [object[]]$FileRecords
    )

    if ($null -eq $FileRecords -or $FileRecords.Count -eq 0) {
        return @()
    }

    $byExt = @{}
    $grandTotalLines = 0

    foreach ($rec in $FileRecords) {
        $ext = $rec.Extension
        if (-not $byExt.ContainsKey($ext)) {
            $byExt[$ext] = [PSCustomObject]@{
                Extension     = $ext
                Files         = 0
                TotalLines    = 0
                NonEmptyLines = 0
                BlankLines    = 0
                Percent       = 0.0
            }
        }

        $entry = $byExt[$ext]
        $entry.Files++
        $entry.TotalLines    += $rec.TotalLines
        $entry.NonEmptyLines += $rec.NonEmptyLines
        $entry.BlankLines    += $rec.BlankLines
        $grandTotalLines     += $rec.TotalLines
    }

    $summaryList = New-Object System.Collections.Generic.List[object]
    foreach ($entry in $byExt.Values) {
        if ($grandTotalLines -gt 0) {
            $entry.Percent = [math]::Round(($entry.TotalLines / $grandTotalLines) * 100, 2)
        }
        $summaryList.Add($entry)
    }

    return @($summaryList | Sort-Object -Property @{ Expression = "TotalLines"; Descending = $true }, @{ Expression = "Extension"; Descending = $false })
}

# ---------------------------------------------------------
# Main Execution
# ---------------------------------------------------------
if (-not (Test-Path -LiteralPath $Path -PathType Container)) {
    Write-Host "Error: Directory path '$Path' does not exist or is not a folder." -ForegroundColor Red
    exit 1
}

$rootItem = Get-Item -LiteralPath $Path
$rootFullPath = $rootItem.FullName

$extensionSet = New-NormalizedExtensionSet -RawExtensions $Extensions
if ($extensionSet.Count -eq 0) {
    Write-Host "Error: At least one valid file extension must be provided in -Extensions." -ForegroundColor Red
    exit 1
}

$excludeDirSet = New-ExcludedDirectorySet -DirectoryNames $ExcludeDirectories

$stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
$scanResult = Invoke-FolderLineCountScan `
    -RootPath $rootFullPath `
    -ConcurrencyLimit $MaxConcurrentFolders `
    -DepthLimit $MaxDepth `
    -ExtensionSet $extensionSet `
    -ExcludeDirSet $excludeDirSet `
    -AllowHidden ([bool]$IncludeHidden)
$stopwatch.Stop()

$summary = @(ConvertTo-ExtensionSummary -FileRecords $scanResult.Files)

foreach ($errText in $scanResult.Errors) {
    Write-Verbose $errText
}

if ($PassThru) {
    if ($Detailed) {
        if ($scanResult.Files.Count -gt 0) {
            foreach ($f in ($scanResult.Files | Sort-Object -Property @{ Expression = "TotalLines"; Descending = $true }, @{ Expression = "FilePath"; Descending = $false })) {
                [PSCustomObject]@{
                    RelativePath  = Get-RelativeDisplayPath -RootPath $rootFullPath -FullPath $f.FilePath
                    FullPath      = $f.FilePath
                    Extension     = $f.Extension
                    TotalLines    = $f.TotalLines
                    NonEmptyLines = $f.NonEmptyLines
                    BlankLines    = $f.BlankLines
                }
            }
        }
    }
    else {
        $summary
    }
    exit 0
}

# Formatted Console Output
$depthDisplay = if ($MaxDepth -lt 0) { "Unlimited" } else { "$MaxDepth" }
$elapsedDisplay = "{0:N2}s" -f $stopwatch.Elapsed.TotalSeconds

Write-Host ""
Write-Host "=========================================================================" -ForegroundColor Cyan
Write-Host "  Lines of Code Report" -ForegroundColor Green
Write-Host "=========================================================================" -ForegroundColor Cyan
Write-Host "  Target Path            : $rootFullPath" -ForegroundColor White
Write-Host "  Max Concurrent Folders : $MaxConcurrentFolders (Peak Active: $($scanResult.PeakConcurrency))" -ForegroundColor DarkGray
Write-Host "  Max Recursion Depth    : $depthDisplay" -ForegroundColor DarkGray
Write-Host "  Folders Scanned        : $($scanResult.FoldersScanned)" -ForegroundColor DarkGray
Write-Host "  Elapsed Time           : $elapsedDisplay" -ForegroundColor DarkGray
Write-Host "=========================================================================" -ForegroundColor Cyan

if ($summary.Count -eq 0) {
    Write-Host ""
    Write-Host "  No matching code files found." -ForegroundColor Yellow
    Write-Host ""
}
else {
    $totalFiles    = ($summary | Measure-Object -Property Files -Sum).Sum
    $totalLines    = ($summary | Measure-Object -Property TotalLines -Sum).Sum
    $totalNonEmpty = ($summary | Measure-Object -Property NonEmptyLines -Sum).Sum
    $totalBlank    = ($summary | Measure-Object -Property BlankLines -Sum).Sum

    Write-Host ""
    $headerFormat = "  {0,-14} {1,8} {2,12} {3,14} {4,12} {5,8}"
    Write-Host ($headerFormat -f "Extension", "Files", "Total Lines", "Non-Empty", "Blank", "Share") -ForegroundColor Yellow
    Write-Host ("  " + ("-" * 73)) -ForegroundColor DarkGray

    foreach ($row in $summary) {
        $shareText = "{0:N2}%" -f $row.Percent
        Write-Host ($headerFormat -f $row.Extension, $row.Files, $row.TotalLines, $row.NonEmptyLines, $row.BlankLines, $shareText) -ForegroundColor White
    }

    Write-Host ("  " + ("-" * 73)) -ForegroundColor DarkGray
    Write-Host ($headerFormat -f "TOTAL", $totalFiles, $totalLines, $totalNonEmpty, $totalBlank, "100.00%") -ForegroundColor Green
    Write-Host ""

    if ($Detailed) {
        Write-Host "  Per-File Breakdown:" -ForegroundColor Cyan
        Write-Host ("  " + ("-" * 73)) -ForegroundColor DarkGray
        $fileFormat = "  {0,-10} {1,10} {2,10} {3,8}  {4}"
        Write-Host ($fileFormat -f "Extension", "Total", "Non-Empty", "Blank", "File") -ForegroundColor Yellow
        Write-Host ("  " + ("-" * 73)) -ForegroundColor DarkGray

        $sortedFiles = $scanResult.Files | Sort-Object -Property @{ Expression = "TotalLines"; Descending = $true }, @{ Expression = "FilePath"; Descending = $false }
        foreach ($fileRec in $sortedFiles) {
            $relPath = Get-RelativeDisplayPath -RootPath $rootFullPath -FullPath $fileRec.FilePath
            Write-Host ($fileFormat -f $fileRec.Extension, $fileRec.TotalLines, $fileRec.NonEmptyLines, $fileRec.BlankLines, $relPath) -ForegroundColor White
        }
        Write-Host ""
    }
}

if ($scanResult.Errors.Count -gt 0) {
    Write-Host "  Warnings: $($scanResult.Errors.Count) item(s) could not be read. Re-run with -Verbose for details." -ForegroundColor Yellow
    Write-Host ""
}

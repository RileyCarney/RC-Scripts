function Write-AuditLog {
    param (
        [string]$Message,
        [ValidateSet("INFO", "WARN", "ERROR", "SUCCESS")]
        [string]$Level = "INFO",
        [string]$LogFile = "",
        [string]$Tag = "",
        [switch]$RespectInteractive
    )

    $timestamp = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
    $tagPart   = if ([string]::IsNullOrWhiteSpace($Tag)) { "" } else { " [$Tag]" }
    $entry     = "[$timestamp] [$Level]$tagPart $Message"

    if (-not $RespectInteractive -or [Environment]::UserInteractive) {
        switch ($Level) {
            "INFO"    { Write-Host $entry -ForegroundColor Cyan }
            "WARN"    { Write-Host $entry -ForegroundColor Yellow }
            "ERROR"   { Write-Host $entry -ForegroundColor Red }
            "SUCCESS" { Write-Host $entry -ForegroundColor Green }
        }
    }

    if (-not [string]::IsNullOrWhiteSpace($LogFile)) {
        try { Add-Content -Path $LogFile -Value $entry -ErrorAction SilentlyContinue } catch {}
    }
}

function Resolve-AgyExecutable {
    param ([string]$PreferredPath = "")

    if (-not [string]::IsNullOrWhiteSpace($PreferredPath) -and (Test-Path -LiteralPath $PreferredPath)) {
        return $PreferredPath
    }

    $cmd = Get-Command "agy.exe" -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }

    $fallback = Join-Path $env:LOCALAPPDATA "agy\bin\agy.exe"
    if (Test-Path -LiteralPath $fallback) { return $fallback }

    return $null
}

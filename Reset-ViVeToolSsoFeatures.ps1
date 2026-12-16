<#
    Reset-ViVeToolSsoFeatures.ps1

    Removes the ViVeTool overrides that disabled the DMA SSO features ("Continue to sign in"
    prompt), so AutoAcceptSsoPermission can take over on supported builds
    (Windows 11 24H2/25H2 with the July 2026 update or later).

    Run it on the devices that get the AutoAcceptSsoPermission registry key
    (build filter returns 0), in device context (SYSTEM).

    Only acts when a feature still has an override. Nothing is written when there is
    nothing to reset.

    A reboot is needed before the reset takes effect.

    Exit codes: 0 = nothing to do or reset done, 1 = error / reset failed

    Recast example (Arguments):
      -LogDir "${KlantDir}\Logs"
#>
param(
    [string]$LogDir,                                              # e.g. "${KlantDir}\Logs"; no usable value = output only
    [string]$ViVeToolPath = "$env:ProgramFiles\ViVeTool\ViVeTool.exe"
)

$ErrorActionPreference = 'Stop'

# Same IDs as the ViVeTool package that disabled them
$featureIds = @(
    47557358  # AccountAndRegionalPolicyEnforcement
    44755022  # DMA_Consent_Consumer
    45833058  # DMASSOCompliance
)

# ---------------------------------------------------------------------------
# Log folder from Recast (no fallback folder: without it, output only)
# ---------------------------------------------------------------------------
function Get-CleanPath([string]$p) {
    if ([string]::IsNullOrWhiteSpace($p)) { return $null }
    $p = $p.Trim().TrimStart('"')
    $p = ($p -split '"')[0].Trim().TrimEnd('\')          # "${KlantDir}\Logs\" -> \" escapes the quote
    if ($p -eq '' -or $p -match '\$\{' -or $p -match '^\\(?!\\)') { return $null }
    return $p
}
$LogDir  = Get-CleanPath $LogDir
$logPath = $null

function Write-Log([string]$msg) {
    $line = "[{0}] {1}" -f (Get-Date -Format u), $msg
    Write-Output $line
    if ($script:logPath) { Add-Content -Path $script:logPath -Value $line }
}

function Start-FileLog {
    if ($script:logPath -or -not $LogDir) { return }
    if (-not (Test-Path $LogDir)) { New-Item -ItemType Directory -Path $LogDir -Force | Out-Null }
    $script:logPath = Join-Path $LogDir 'ViVeToolSsoReset.log'
}

# True when ViVeTool reports a configured state for the feature (i.e. an override exists)
function Test-Override([int]$id) {
    $out = (& $ViVeToolPath /query "/id:$id" 2>&1 | Out-String)
    return ($out -match 'State\s*:\s*(Disabled|Enabled)')
}

# ---------------------------------------------------------------------------
# Checks
# ---------------------------------------------------------------------------
if (-not (Test-Path -LiteralPath $ViVeToolPath)) {
    Write-Output "ViVeTool not found at $ViVeToolPath. Nothing to reset."
    exit 0
}

try {
    $toReset = @($featureIds | Where-Object { Test-Override $_ })
    if ($toReset.Count -eq 0) {
        Write-Output "No ViVeTool overrides found for $($featureIds -join ', '). Nothing to do."
        exit 0
    }

    # ---- From here on there is work: start the log file ----
    Start-FileLog
    Write-Log "Starting ViVeTool reset for feature(s): $($toReset -join ', ')"

    foreach ($id in $toReset) {
        $out = (& $ViVeToolPath /reset "/id:$id" 2>&1 | Out-String).Trim()
        Write-Log "Reset $id : $($out -replace '\s*\r?\n\s*', ' | ')"
    }

    # Verify
    $left = @($toReset | Where-Object { Test-Override $_ })
    if ($left.Count -gt 0) {
        Write-Log "ERROR: override still present for: $($left -join ', ')"
        Write-Log "Reset finished with errors.`r`n"
        exit 1
    }

    Write-Log "All overrides removed. A reboot is needed before the change takes effect."
    Write-Log "Reset completed successfully.`r`n"
    exit 0
}
catch {
    Start-FileLog
    Write-Log "ERROR: $($_.Exception.Message)"
    exit 1
}

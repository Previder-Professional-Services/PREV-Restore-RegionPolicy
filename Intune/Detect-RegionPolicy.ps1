<#
    Detect-RegionPolicy.ps1  -  Intune Remediations: DETECTION script

    Reports whether Remediate-RegionPolicy.ps1 has work to do. It uses exactly the same
    checks as the remediation, but changes nothing and writes no log file.

      exit 0  = compliant: nothing to repair (remediation will not run)
      exit 1  = repair needed (Intune runs Remediate-RegionPolicy.ps1)

    Intune cannot pass parameters, so set the two values in the CONFIGURATION block
    below. Use the SAME values as in Remediate-RegionPolicy.ps1.
#>
param(
    # ======================= CONFIGURATION (edit before uploading) =======================
    # Folder that holds the patch log (RegionPolicyPatch.log) of the original patch script
    [string]$LogDir   = 'C:\ProgramData\RegionPolicyPatch\Logs',
    # Patch log file(s) or folder(s) to check; several separated by ';'.
    # Empty = <LogDir>\RegionPolicyPatch.log + C:\ProgramData\RegionPolicyPatch\Logs\RegionPolicyPatch.log
    [string]$PatchLog = 'C:\ProgramData\RegionPolicyPatch\Logs\RegionPolicyPatch.log',
    # =====================================================================================

    # --- Testing only ---
    [string]$WindowsDir = $env:SystemRoot,
    [switch]$TestMode           # skips the permission check (test files are not owned by TrustedInstaller)
)

$ErrorActionPreference = 'Stop'
$fileName = 'IntegratedServicesRegionPolicySet.json'
$signIn   = 'Automatic app sign-in'
$tiSid    = 'S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464'   # NT SERVICE\TrustedInstaller

# ---------------------------------------------------------------------------
# Patch log locations (same rules as the remediation)
# ---------------------------------------------------------------------------
function Get-CleanPath([string]$p) {
    if ([string]::IsNullOrWhiteSpace($p)) { return $null }
    $p = $p.Trim().TrimStart('"')
    $p = ($p -split '"')[0].Trim().TrimEnd('\')
    if ($p -eq '' -or $p -match '\$\{' -or $p -match '^\\(?!\\)') { return $null }
    return $p
}

$LogDir = Get-CleanPath $LogDir
$patchLogs = New-Object System.Collections.Generic.List[string]
$given = @("$PatchLog" -split ';' | ForEach-Object { Get-CleanPath $_ } | Where-Object { $_ })
if ($given.Count -gt 0) {
    foreach ($p in $given) {
        if ((Test-Path -LiteralPath $p -PathType Container) -or -not [IO.Path]::HasExtension($p)) {
            $p = Join-Path $p 'RegionPolicyPatch.log'
        }
        $patchLogs.Add($p)
    }
} else {
    if ($LogDir) { $patchLogs.Add((Join-Path $LogDir 'RegionPolicyPatch.log')) }
    $patchLogs.Add((Join-Path $env:ProgramData 'RegionPolicyPatch\Logs\RegionPolicyPatch.log'))
}

# ---------------------------------------------------------------------------
# Helpers (identical to the remediation)
# ---------------------------------------------------------------------------
function Read-PolicyFile([string]$path) {
    try {
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $null }
        $bytes = [System.IO.File]::ReadAllBytes($path)
        $bom   = ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF)
        $text  = (New-Object System.Text.UTF8Encoding($false)).GetString($bytes).TrimStart([char]0xFEFF)
        $json  = $text | ConvertFrom-Json
        if (-not $json.policies) { return $null }

        $other = New-Object System.Collections.Generic.List[string]
        $list  = $null
        foreach ($p in $json.policies) {
            if ($p.'$comment' -eq $signIn) { $list = @($p.conditions.region.disabled | ForEach-Object { "$_".ToUpper() }) }
            else { $other.Add(($p | ConvertTo-Json -Depth 20 -Compress)) }
        }
        if ($null -eq $list) { return $null }

        [pscustomobject]@{
            Path     = $path
            Hash     = (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash
            Bom      = $bom
            Header   = "$($json.'$schema')|$($json.version)"
            Other    = ($other -join "`n")
            Disabled = $list
        }
    } catch { return $null }
}

function Test-SameBuild($a, $b) { ($a.Header -eq $b.Header) -and ($a.Other -eq $b.Other) }

function Test-PatchedPermissions([string]$path) {
    $acl   = Get-Acl -LiteralPath $path
    $owner = $acl.GetOwner([System.Security.Principal.SecurityIdentifier]).Value
    if ($owner -ne $tiSid) { return $true }
    $sysFull = $acl.GetAccessRules($true, $false, [System.Security.Principal.SecurityIdentifier]) | Where-Object {
        $_.IdentityReference.Value -eq 'S-1-5-18' -and $_.AccessControlType -eq 'Allow' -and
        ($_.FileSystemRights -band [System.Security.AccessControl.FileSystemRights]::FullControl) -eq [System.Security.AccessControl.FileSystemRights]::FullControl
    }
    return [bool]$sysFull
}

try {
    # -----------------------------------------------------------------------
    # 0. Patch log: was anything modified at all?
    # -----------------------------------------------------------------------
    $modifiedPattern = "Removing from disabled list|removed and file saved|removed from disabled list|Removed all regions|File saved\."
    $logHits = @()
    foreach ($l in $patchLogs) {
        if ($l -and (Test-Path -LiteralPath $l)) { $logHits += @(Select-String -LiteralPath $l -Pattern $modifiedPattern) }
    }
    if ($logHits.Count -eq 0) {
        Write-Output "Compliant: no modification in patch log ($($patchLogs -join ', '))."
        exit 0
    }

    # -----------------------------------------------------------------------
    # 1. Per file: would the remediation repair something?
    # -----------------------------------------------------------------------
    $is32on64 = [Environment]::Is64BitOperatingSystem -and -not [Environment]::Is64BitProcess -and ($WindowsDir -eq $env:SystemRoot)
    $sys32    = Join-Path $WindowsDir $(if ($is32on64) { 'Sysnative' } else { 'System32' })
    $wow64    = Join-Path $WindowsDir 'SysWOW64'

    $targets = @(
        @{ Path = Join-Path $sys32 $fileName; Sibling = Join-Path $wow64 $fileName; Arch = 'amd64' }
        @{ Path = Join-Path $wow64 $fileName; Sibling = Join-Path $sys32 $fileName; Arch = 'wow64' }
    ) | Where-Object { Test-Path -LiteralPath $_.Path }

    $winSxS = @()
    $sxsRoot = Join-Path $WindowsDir 'WinSxS'
    if (Test-Path $sxsRoot) {
        $winSxS = @(Get-ChildItem -Path $sxsRoot -Directory -Filter '*policy-deviceregion*' -ErrorAction SilentlyContinue |
            ForEach-Object { Join-Path $_.FullName $fileName } |
            Where-Object { Test-Path -LiteralPath $_ })
    }

    $findings = New-Object System.Collections.Generic.List[string]

    foreach ($t in $targets) {
        $current = Read-PolicyFile $t.Path
        if (-not $current) { $findings.Add("$($t.Path): damaged or unreadable"); continue }

        $candidates = @("$($t.Path).bak", $t.Sibling) `
            + @($winSxS | Where-Object { $_ -match ('\\' + $t.Arch + '_') }) `
            + @($winSxS | Where-Object { $_ -notmatch ('\\' + $t.Arch + '_') })

        $reason = $null
        foreach ($c in $candidates) {
            $ref = Read-PolicyFile $c
            if (-not $ref -or $ref.Hash -eq $current.Hash -or $ref.Bom) { continue }
            if (-not (Test-SameBuild $ref $current)) { continue }
            if (@($current.Disabled | Where-Object { $ref.Disabled -notcontains $_ }).Count -gt 0) { continue }

            $removed = @($ref.Disabled | Where-Object { $current.Disabled -notcontains $_ })
            if ($removed.Count -gt 0) { $reason = "region(s) removed from '$signIn': $($removed -join ',')" }
            elseif ($current.Bom)     { $reason = 'rewritten by the patch (formatting/BOM)' }
            else { continue }
            break
        }

        if (-not $reason) {
            if ($current.Bom) { $reason = 'rewritten by the patch (BOM), no usable original on disk' }
            elseif (-not $TestMode -and (Test-PatchedPermissions $t.Path)) { $reason = 'permissions changed by the patch' }
        }
        if ($reason) { $findings.Add("$($t.Path): $reason") }
    }

    if ($findings.Count -gt 0) {
        Write-Output ("Repair needed: " + ($findings -join ' | '))
        exit 1
    }
    Write-Output "Compliant: policy file and permissions match the original."
    exit 0
}
catch {
    # Could not determine the state: report it and let the remediation decide
    Write-Output "Detection error: $($_.Exception.Message)"
    exit 1
}

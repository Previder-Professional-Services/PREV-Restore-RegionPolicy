<#
    Remediate-RegionPolicy.ps1  -  Intune Remediations: REMEDIATION script

    Intune version of Restore-RegionPolicy.ps1. Identical, except that Intune cannot pass
    parameters: set -LogDir and -PatchLog in the CONFIGURATION block below, with the SAME
    values as in Detect-RegionPolicy.ps1.

    Undoes the RegionPolicyPatch on IntegratedServicesRegionPolicySet.json, but ONLY when needed.

    Order:
      0. The patch log must show that the file was actually modified. Otherwise: do nothing.
      1. Is the file really modified? Compare with a trusted original of the SAME build
         (identical everywhere except the 'Automatic app sign-in' region list).
         No difference found  -> do nothing.
      2. Restore source, first one that is valid wins:
           a. IntegratedServicesRegionPolicySet.json.bak next to the file
           b. Windows' own original: the copy in the other architecture folder
              (System32 <-> SysWOW64) or in WinSxS
           c. Last resort: DISM /RestoreHealth + SFC /scanfile
      3. Put back the original permissions (owner TrustedInstaller, protected DACL).

    Nothing is written (not even the log) when no repair is needed.

    Exit codes: 0 = nothing needed or restored, 1 = error / could not restore

    Output is shown in Intune (pre/post-remediation output). With LogDir set, it is also
    written to <LogDir>\RegionPolicyPatch.log.
#>
param(
    # ======================= CONFIGURATION (edit before uploading) =======================
    # Folder where this script logs (and where the patch log usually is). Empty = output only.
    [string]$LogDir   = 'C:\ProgramData\RegionPolicyPatch\Logs',
    # Patch log file(s) or folder(s) to check; several separated by ';'.
    # Empty = <LogDir>\RegionPolicyPatch.log + C:\ProgramData\RegionPolicyPatch\Logs\RegionPolicyPatch.log
    [string]$PatchLog = 'C:\ProgramData\RegionPolicyPatch\Logs\RegionPolicyPatch.log',
    # =====================================================================================
    [switch]$RemoveBackup,      # delete the .bak after a successful restore

    # --- Testing only ---
    [string]$WindowsDir = $env:SystemRoot,
    [switch]$TestMode           # no takeown/icacls/ACL/DISM/SFC; only reports what it would do
)

$ErrorActionPreference = 'Stop'
$fileName = 'IntegratedServicesRegionPolicySet.json'
$signIn   = 'Automatic app sign-in'

# Original permissions (Windows 11 25H2, identical for System32 and SysWOW64)
$tiSid         = 'S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464'
$originalSddl  = "O:${tiSid}G:${tiSid}D:P(A;;0x1200a9;;;SY)(A;;0x1200a9;;;BA)(A;;0x1200a9;;;BU)(A;;FA;;;${tiSid})(A;;0x1200a9;;;AC)(A;;0x1200a9;;;S-1-15-2-2)"
$groupDaclSddl = $originalSddl -replace '^O:[^G]+', ''

# ---------------------------------------------------------------------------
# Path parameters from Recast
# ---------------------------------------------------------------------------
# Cleans a path argument. Returns $null when empty or when Recast did not substitute
# the variable (literal '${KlantDir}', or '\Logs' because the variable was empty).
# Also handles a trailing backslash: in "${KlantDir}\Logs\" the \" escapes the quote, so Windows
# glues the rest of the command line onto this value (C:\Klant\Logs" -PatchLog ...). Cut at the first quote.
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
        # A folder (or a path without extension) means: RegionPolicyPatch.log in that folder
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
# Logging: buffered until we know a repair is needed (no repair = no writes)
# ---------------------------------------------------------------------------
$script:logBuffer = New-Object System.Collections.Generic.List[string]
$script:logPath   = $null

function Write-Log([string]$msg) {
    $line = "[{0}] {1}" -f (Get-Date -Format u), $msg
    Write-Output $line
    if ($script:logPath) { Add-Content -Path $script:logPath -Value $line }
    else { $script:logBuffer.Add($line) }
}

function Start-FileLog {
    if ($script:logPath) { return }
    # The log location comes only from -LogDir (Recast); without it: output only
    if (-not $LogDir) { return }
    if (-not (Test-Path $LogDir)) { New-Item -ItemType Directory -Path $LogDir -Force | Out-Null }
    $script:logPath = Join-Path $LogDir 'RegionPolicyPatch.log'
    if ($script:logBuffer.Count -gt 0) { Add-Content -Path $script:logPath -Value $script:logBuffer.ToArray() }
    $script:logBuffer.Clear()
}

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
function Read-PolicyFile([string]$path) {
    # Returns $null when missing or not valid JSON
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
            Other    = ($other -join "`n")      # everything except the sign-in entry
            Disabled = $list
        }
    } catch { return $null }
}

# Same build = identical except for the sign-in region list
function Test-SameBuild($a, $b) {
    ($a.Header -eq $b.Header) -and ($a.Other -eq $b.Other)
}

# Regions that are disabled in $reference but missing in $current
function Get-RemovedRegions($reference, $current) {
    @($reference.Disabled | Where-Object { $current.Disabled -notcontains $_ })
}

function Set-OriginalPermissions([string]$path) {
    # Order matters: while SYSTEM still has Full control, first change the owner,
    # then group + DACL. Setting the DACL first leaves SYSTEM read-only, after which
    # changing the owner fails with access denied (icacls exit code 5).

    # 0. Make sure SYSTEM can change owner and DACL (also when an earlier run stopped halfway)
    takeown /f $path | Out-Null
    icacls $path /grant "*S-1-5-18:F" | Out-Null

    # 1. Owner -> TrustedInstaller (same method the patch script used successfully)
    $acl = Get-Acl -LiteralPath $path
    $acl.SetOwner((New-Object System.Security.Principal.SecurityIdentifier $tiSid))
    Set-Acl -LiteralPath $path -AclObject $acl

    # 2. Group + protected DACL (removes the SYSTEM Full control grant)
    $sec = New-Object System.Security.AccessControl.FileSecurity
    $sec.SetSecurityDescriptorSddlForm($groupDaclSddl)
    Set-Acl -LiteralPath $path -AclObject $sec

    # 3. Verify. Set-Acl adds the 'auto-inherited' control flag (D:PAI instead of D:P);
    #    that flag grants nothing and does nothing on a protected DACL, so it is ignored here.
    $now = (Get-Acl -LiteralPath $path).Sddl
    if (($now -replace '(D:P)AI', '$1') -ne $originalSddl) { throw "Permissions differ from original. Current SDDL: $now" }
}

# Traces the patch leaves in the permissions: owner is not TrustedInstaller,
# or SYSTEM has an explicit Full control entry (icacls /grant SYSTEM:F).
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

# ---------------------------------------------------------------------------
# 0. Patch log: was anything modified at all?
# ---------------------------------------------------------------------------
# Lines written by the old and the new patch script when the file was changed
$modifiedPattern = "Removing from disabled list|removed and file saved|removed from disabled list|Removed all regions|File saved\."

$logHits = @()
foreach ($l in $patchLogs) {
    if ($l -and (Test-Path -LiteralPath $l)) {
        $logHits += @(Select-String -LiteralPath $l -Pattern $modifiedPattern)
    }
}
if ($logHits.Count -eq 0) {
    Write-Output "No modification found in patch log ($($patchLogs -join ', ')). Nothing to do."
    exit 0
}
$logRegions = @($logHits | ForEach-Object { if ($_.Line -match "'([A-Za-z]{2})'") { $Matches[1].ToUpper() } } | Sort-Object -Unique)

# ---------------------------------------------------------------------------
# Paths (avoid WOW64 redirection when started from a 32-bit agent)
# ---------------------------------------------------------------------------
$is32on64 = [Environment]::Is64BitOperatingSystem -and -not [Environment]::Is64BitProcess -and ($WindowsDir -eq $env:SystemRoot)
$sys32    = Join-Path $WindowsDir $(if ($is32on64) { 'Sysnative' } else { 'System32' })
$wow64    = Join-Path $WindowsDir 'SysWOW64'
$tools    = $sys32   # dism.exe / sfc.exe must be the 64-bit versions

# Both copies are checked: a 32-bit agent may have patched SysWOW64 instead of System32
$targets = @(
    @{ Path = Join-Path $sys32 $fileName; Sibling = Join-Path $wow64 $fileName; Arch = 'amd64' }
    @{ Path = Join-Path $wow64 $fileName; Sibling = Join-Path $sys32 $fileName; Arch = 'wow64' }
) | Where-Object { Test-Path -LiteralPath $_.Path }

# Windows' own copies in the component store (skip the \r\ and \f\ delta folders)
$winSxS = @()
$sxsRoot = Join-Path $WindowsDir 'WinSxS'
if (Test-Path $sxsRoot) {
    $winSxS = @(Get-ChildItem -Path $sxsRoot -Directory -Filter '*policy-deviceregion*' -ErrorAction SilentlyContinue |
        ForEach-Object { Join-Path $_.FullName $fileName } |
        Where-Object { Test-Path -LiteralPath $_ })
}

# ---------------------------------------------------------------------------
# 1 + 2. Per file: repair needed? If so, from which source?
# ---------------------------------------------------------------------------
$exitCode = 0
$didWork  = $false

foreach ($t in $targets) {
    $current = Read-PolicyFile $t.Path
    if (-not $current) {
        # Damaged / unreadable file: definitely needs repair
        $current = [pscustomobject]@{ Path = $t.Path; Hash = ''; Bom = $true; Header = ''; Other = ''; Disabled = @() }
        $broken  = $true
    } else { $broken = $false }

    $candidates = @(
        @{ Kind = 'backup';  Path = "$($t.Path).bak" }
        @{ Kind = 'windows'; Path = $t.Sibling }
    ) + @($winSxS | Where-Object { $_ -match ('\\' + $t.Arch + '_') } | ForEach-Object { @{ Kind = 'windows'; Path = $_ } }) `
      + @($winSxS | Where-Object { $_ -notmatch ('\\' + $t.Arch + '_') } | ForEach-Object { @{ Kind = 'windows'; Path = $_ } })

    $source = $null
    $reason = $null
    foreach ($c in $candidates) {
        $ref = Read-PolicyFile $c.Path
        if (-not $ref) { continue }
        if ($ref.Hash -eq $current.Hash) { continue }                       # same bytes: tells us nothing
        if ($ref.Bom) { continue }                                          # written by PowerShell 5.1 = patched copy
        if (-not $broken -and -not (Test-SameBuild $ref $current)) {        # other build (e.g. after a Windows update)
            if ($c.Kind -eq 'backup') { Write-Log "Backup is from a different build, skipped: $($c.Path)" }
            continue
        }
        if (-not $broken -and @($current.Disabled | Where-Object { $ref.Disabled -notcontains $_ }).Count -gt 0) { continue }

        $removed = Get-RemovedRegions $ref $current
        if ($broken)                { $reason = 'file is damaged or unreadable' }
        elseif ($removed.Count -gt 0) { $reason = "region(s) removed from '$signIn': $($removed -join ',')" }
        elseif ($current.Bom)       { $reason = 'file was rewritten by the patch (formatting/BOM)' }
        else { continue }                                                   # identical content: nothing to repair

        $source = $c
        break
    }

    # No usable reference: only act when there is hard evidence the file was rewritten
    if (-not $source) {
        if ($current.Bom -or $broken) {
            $reason = if ($broken) { 'file is damaged or unreadable' } else { 'file was rewritten by the patch (BOM), no usable original found' }
            $source = @{ Kind = 'dism'; Path = $null }
        } elseif (-not $TestMode -and (Test-PatchedPermissions $t.Path)) {
            # Content is original, but owner/permissions still carry traces of the patch
            # (e.g. an earlier restore that could not set the owner)
            $reason = 'content is original, but permissions were changed by the patch'
            $source = @{ Kind = 'permissions'; Path = $null }
        } else {
            Write-Output "$($t.Path): matches the original, no repair needed."
            continue
        }
    }

    # ---- From here on a repair is needed: start writing the log ----
    if (-not $didWork) {
        Start-FileLog
        Write-Log "Starting restore. Patch log reports change(s) for region(s): $(if ($logRegions) { $logRegions -join ',' } else { 'unknown' })"
        $didWork = $true
    }
    Write-Log "$($t.Path): repair needed - $reason"

    $ok = $false
    if ($TestMode) {
        Write-Log "TEST MODE: would restore from [$($source.Kind)] $($source.Path)"
        if ($source.Kind -ne 'dism') { [System.IO.File]::WriteAllBytes($t.Path, [System.IO.File]::ReadAllBytes($source.Path)) }
        $ok = $true
    }
    else {
        try {
            takeown /f $t.Path | Out-Null
            icacls $t.Path /grant "*S-1-5-18:F" | Out-Null

            if ($source.Kind -eq 'permissions') {
                $ok = $true    # only the permissions; done in finally
            }
            elseif ($source.Kind -ne 'dism') {
                # Byte-for-byte copy of the original (writes through the WinSxS hard link as well)
                [System.IO.File]::WriteAllBytes($t.Path, [System.IO.File]::ReadAllBytes($source.Path))
                Write-Log "Restored from [$($source.Kind)] $($source.Path)"
                $ok = $true
            }
            else {
                # Last resort: the WinSxS copy is a hard link to the patched file, so repair the
                # component store from Windows Update first, then let SFC put the file back.
                Write-Log "No usable original on disk. Running DISM /RestoreHealth (can take a while)..."
                & (Join-Path $tools 'dism.exe') /Online /Cleanup-Image /RestoreHealth /NoRestart | Out-Null
                Write-Log "DISM exit code: $LASTEXITCODE"
                & (Join-Path $tools 'sfc.exe') "/scanfile=$($t.Path)" | Out-Null
                Write-Log "SFC exit code: $LASTEXITCODE"

                $after = Read-PolicyFile $t.Path
                if ($after -and -not $after.Bom -and $after.Hash -ne $current.Hash) {
                    Write-Log "Restored by DISM/SFC."
                    $ok = $true
                } else {
                    Write-Log "ERROR: DISM/SFC did not restore the file."
                }
            }
        }
        catch {
            Write-Log "ERROR: $($_.Exception.Message)"
        }
        finally {
            # Always put back the original permissions once we touched the file
            try {
                Set-OriginalPermissions $t.Path
                Write-Log "Original permissions restored (owner TrustedInstaller, protected DACL)."
            } catch {
                Write-Log "ERROR restoring permissions: $($_.Exception.Message)"
                $ok = $false
            }
        }
    }

    if ($ok) {
        if ($RemoveBackup -and (Test-Path -LiteralPath "$($t.Path).bak")) {
            Remove-Item -LiteralPath "$($t.Path).bak" -Force
            Write-Log "Backup removed: $($t.Path).bak"
        }
    } else {
        $exitCode = 1
    }
}

if (-not $didWork) {
    Write-Output "No repair needed."
    exit 0
}

Write-Log ("Restore finished {0}.`r`n" -f $(if ($exitCode -eq 0) { 'successfully' } else { 'with errors' }))
exit $exitCode

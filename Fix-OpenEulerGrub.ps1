<#
.SYNOPSIS
  openEuler + Windows dual-boot GRUB quick patch (run on Windows side).

.DESCRIPTION
  Mounts the EFI System Partition temporarily and edits \EFI\openEuler\grub.cfg:
    -Mode UnrestrictWindows  Add --unrestricted to the Windows menuentry (keeps GRUB edit password, only Windows entry is passwordless)
    -Mode RemovePassword     Remove top-level superusers / password_pbkdf2 lines (all entries passwordless)
    -Mode Status             Show current state only, no changes
  -DryRun                    Report what would change without writing to disk

  NOTE: This edits the generated grub.cfg on the ESP, so it takes effect on next boot.
        Running grub2-mkconfig inside openEuler (or a kernel update) regenerates grub.cfg
        and overwrites this patch. For a persistent fix run oe-grub-fix.sh in openEuler.

.EXAMPLE
  powershell -ExecutionPolicy Bypass -File .\Fix-OpenEulerGrub.ps1 -Mode Status
  powershell -ExecutionPolicy Bypass -File .\Fix-OpenEulerGrub.ps1 -Mode UnrestrictWindows
#>
[CmdletBinding()]
param(
    [ValidateSet('Status', 'UnrestrictWindows', 'RemovePassword')]
    [string]$Mode = 'UnrestrictWindows',
    [switch]$DryRun
)

$ErrorActionPreference = 'Stop'

function Test-Admin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    return (New-Object Security.Principal.WindowsPrincipal($id)).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Get-CandidateEspVolumes {
    $vols = @()
    $parts = Get-Partition -ErrorAction SilentlyContinue | Where-Object {
        $_.Type -eq 'System' -and $_.Size -gt 50MB
    }
    foreach ($p in $parts) {
        foreach ($ap in $p.AccessPaths) {
            if ($ap -match '^\\\\\?\\Volume\{') { $vols += $ap }
        }
    }
    return $vols
}

function Get-WindowsGrubEntries {
    param([string]$Raw)
    $res = @()
    foreach ($l in ($Raw -split "`n")) {
        if ($l -match '^\s*menuentry\s' -and $l -match '--class\s+windows') { $res += $l }
    }
    return $res
}

if (-not (Test-Admin)) {
    Write-Host '[x] Administrator PowerShell is required.' -ForegroundColor Red
    exit 1
}

# ---------- locate ESP and mount it ----------
$mountLetter = $null
$volPath = $null
$oeDir = $null
$cfgPath = $null

$used = @((Get-PSDrive -PSProvider FileSystem -ErrorAction SilentlyContinue).Name)
foreach ($vol in (Get-CandidateEspVolumes)) {
    foreach ($letter in 'S', 'T', 'U', 'V', 'W', 'X', 'Y', 'Z') {
        if ($used -contains $letter) { continue }
        & "$env:SystemRoot\System32\mountvol.exe" "${letter}:" $vol | Out-Null
        Start-Sleep -Milliseconds 400
        if (-not (Test-Path -LiteralPath "${letter}:\")) { continue }

        $candEfi = "${letter}:\EFI"
        $candOe = $null
        if (Test-Path -LiteralPath $candEfi) {
            $candOe = Get-ChildItem -LiteralPath $candEfi -Directory -ErrorAction SilentlyContinue |
                Where-Object { $_.Name -ieq 'openEuler' } | Select-Object -First 1
        }
        if ($candOe -and (Test-Path -LiteralPath (Join-Path $candOe.FullName 'grub.cfg'))) {
            $mountLetter = $letter
            $volPath = $vol
            $oeDir = $candOe.FullName
            $cfgPath = Join-Path $candOe.FullName 'grub.cfg'
            break
        }
        & "$env:SystemRoot\System32\mountvol.exe" "${letter}:" /d | Out-Null
    }
    if ($cfgPath) { break }
}

if (-not $cfgPath) {
    Write-Host '[x] No \EFI\openEuler\grub.cfg found on any EFI System Partition.' -ForegroundColor Red
    exit 1
}

try {
    $raw = [System.IO.File]::ReadAllText($cfgPath)
    $nl = if ($raw.Contains("`r`n")) { "`r`n" } else { "`n" }

    $hasTopSuper = [regex]::IsMatch($raw, '(?m)^set\s+superusers=')
    $hasTopPw = [regex]::IsMatch($raw, '(?m)^password_pbkdf2\s+')
    $hasUserCfg = Test-Path -LiteralPath (Join-Path $oeDir 'user.cfg')

    Write-Host ("ESP mounted  : {0}:  ({1})" -f $mountLetter, $volPath)
    Write-Host ("grub.cfg     : {0}" -f $cfgPath)
    if ($hasTopSuper -or $hasTopPw) {
        Write-Host 'GRUB password: ENABLED (top-level superusers / password_pbkdf2 lines present)'
    }
    else {
        Write-Host 'GRUB password: DISABLED (no top-level superusers line)'
    }

    if ($Mode -eq 'Status') {
        Write-Host ''
        Write-Host 'Menu entries ([U]=passwordless, [R]=password required):'
        foreach ($l in ($raw -split [regex]::Escape($nl))) {
            if ($l -match '^\s*menuentry\s') {
                $flag = if ($l -match '--unrestricted') { 'U' } else { 'R' }
                $show = $l -replace '\s*\{.*$', ''
                Write-Host ("  [{0}] {1}" -f $flag, $show)
            }
        }
        Write-Host ("user.cfg     : {0}" -f $(if ($hasUserCfg) { 'present (affects remove-password)' } else { 'absent' }))
        return
    }

    if ($Mode -eq 'UnrestrictWindows') {
        $lines = $raw -split [regex]::Escape($nl)
        $changed = 0
        $already = 0
        for ($i = 0; $i -lt $lines.Count; $i++) {
            $l = $lines[$i]
            if (($l -match '^\s*menuentry\s') -and ($l -match '--class\s+windows')) {
                if ($l -match '--unrestricted') {
                    $already++
                }
                elseif ($l -match '\{\s*$') {
                    $lines[$i] = $l -replace '\s*\{\s*$', ' --unrestricted {'
                    $changed++
                }
            }
        }
        if ($changed -eq 0) {
            if ($already -gt 0) {
                Write-Host '[+] Windows entry already has --unrestricted, nothing to do.' -ForegroundColor Green
            }
            else {
                Write-Host '[x] No Windows menuentry (--class windows) found in grub.cfg.' -ForegroundColor Red
                exit 1
            }
            return
        }
        $new = $lines -join $nl
        if ($DryRun) {
            Write-Host ("[dry-run] Would add --unrestricted to {0} Windows menuentry; nothing written." -f $changed) -ForegroundColor Yellow
            foreach ($l in $lines) {
                if (($l -match '^\s*menuentry\s') -and ($l -match '--class\s+windows')) {
                    Write-Host ("  => {0}" -f $l)
                }
            }
            return
        }
        $bk = "{0}.bak-{1}" -f $cfgPath, (Get-Date -Format 'yyyyMMdd-HHmmss')
        Copy-Item -LiteralPath $cfgPath -Destination $bk -Force
        [System.IO.File]::WriteAllText($cfgPath, $new, (New-Object System.Text.UTF8Encoding($false)))
        $chk = [System.IO.File]::ReadAllText($cfgPath)
        if ([regex]::Matches($chk, '(?m)^\s*menuentry\s.*--class\s+windows.*--unrestricted').Count -lt 1) {
            Copy-Item -LiteralPath $bk -Destination $cfgPath -Force
            Write-Host '[x] Post-write verification failed, rolled back.' -ForegroundColor Red
            exit 1
        }
        Write-Host ("[+] Done: patched {0} Windows menuentry, backup at {1}" -f $changed, $bk) -ForegroundColor Green
        Write-Host '    Reboot and select Windows: no username/password prompt should appear.'
        Write-Host '    NOTE: temporary ESP patch. grub2-mkconfig in openEuler will overwrite it;' -ForegroundColor Yellow
        Write-Host '          for persistence run oe-grub-fix.sh unrestrict-win inside openEuler.' -ForegroundColor Yellow
        return
    }

    if ($Mode -eq 'RemovePassword') {
        $pattern = '(?m)^(set\s+superusers=.*|password_pbkdf2\s+.*)[ \t]*\r?\n'
        $removed = [regex]::Matches($raw, $pattern).Count
        if ($removed -eq 0) {
            Write-Host '[+] No top-level superusers / password_pbkdf2 lines, nothing to do.' -ForegroundColor Green
            return
        }
        $new = [regex]::Replace($raw, $pattern, '')
        if ($DryRun) {
            Write-Host ("[dry-run] Would remove {0} top-level password lines; nothing written." -f $removed) -ForegroundColor Yellow
            return
        }
        $bk = "{0}.bak-{1}" -f $cfgPath, (Get-Date -Format 'yyyyMMdd-HHmmss')
        Copy-Item -LiteralPath $cfgPath -Destination $bk -Force
        [System.IO.File]::WriteAllText($cfgPath, $new, (New-Object System.Text.UTF8Encoding($false)))
        $userCfg = Join-Path $oeDir 'user.cfg'
        if (Test-Path -LiteralPath $userCfg) {
            Remove-Item -LiteralPath $userCfg -Force
            Write-Host ("[i] Removed {0}" -f $userCfg)
        }
        $chk = [System.IO.File]::ReadAllText($cfgPath)
        if ([regex]::IsMatch($chk, '(?m)^set\s+superusers=')) {
            Copy-Item -LiteralPath $bk -Destination $cfgPath -Force
            Write-Host '[x] Post-write verification failed, rolled back.' -ForegroundColor Red
            exit 1
        }
        Write-Host ("[+] Done: removed {0} password lines, backup at {1}" -f $removed, $bk) -ForegroundColor Green
        Write-Host '    All GRUB entries and "e" editing will be passwordless (physical security risk).'
        Write-Host '    NOTE: temporary ESP patch. grub2-mkconfig in openEuler will restore it;' -ForegroundColor Yellow
        Write-Host '          for persistence run oe-grub-fix.sh remove-password inside openEuler.' -ForegroundColor Yellow
        return
    }
}
finally {
    if ($mountLetter) {
        & "$env:SystemRoot\System32\mountvol.exe" "${mountLetter}:" /d | Out-Null
        Start-Sleep -Milliseconds 300
    }
}

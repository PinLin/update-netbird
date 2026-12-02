#Requires -Version 5.1
# Usage: update-netbird-for-windows.ps1 [version] [-AdminUser DOMAIN\user]
param([string]$Version, [string]$AdminUser)
$ErrorActionPreference = 'Stop'
$ProgressPreference    = 'SilentlyContinue'

# ---------- Constants ----------
$NetbirdRepo         = 'netbirdio/netbird'
$NetbirdDefaultExe   = 'C:\Program Files\Netbird\netbird.exe'
$ElevationTimeoutMin = 15

# ---------- Privilege / session helpers ----------
function Test-Admin {
    ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Test-SshSession {
    [bool]($env:SSH_CLIENT -or $env:SSH_CONNECTION)
}

function Get-AdminGroupMembers {
    # Use well-known SID so it works on any Windows locale.
    $group = Get-LocalGroup -SID 'S-1-5-32-544' -ErrorAction Stop
    Get-LocalGroupMember -Group $group.Name -ErrorAction Stop
}

function Test-CurrentUserInAdmins {
    try {
        $current = "$env:USERDOMAIN\$env:USERNAME"
        return [bool]((Get-AdminGroupMembers) | Where-Object { $_.Name -ieq $current })
    } catch {
        return $false
    }
}

function Find-AdminUser {
    $members = Get-AdminGroupMembers
    $current = "$env:USERDOMAIN\$env:USERNAME"

    $candidates = @(foreach ($m in $members) {
        if ($m.ObjectClass -ne 'User') { continue }
        if ($m.Name -ieq $current)     { continue }   # cannot runas to self
        if ($m.PrincipalSource -eq 'Local') {
            $short = ($m.Name -split '\\')[-1]
            $u = Get-LocalUser -Name $short -ErrorAction SilentlyContinue
            if (-not ($u -and $u.Enabled)) { continue }
        }
        # AD / AzureAD principals: assume enabled (no module dependency).
        $m.Name
    })

    if ($candidates.Count -eq 0) {
        if ($members | Where-Object { $_.Name -ieq $current }) {
            throw "$current is an admin but this session is not elevated; run from an elevated shell or ssh"
        }
        throw 'no usable admin account, pass -AdminUser'
    }
    if ($candidates.Count -eq 1) { return $candidates[0] }

    Write-Host 'Multiple admin accounts available:'
    for ($i = 0; $i -lt $candidates.Count; $i++) {
        Write-Host ("  [{0}] {1}" -f $i, $candidates[$i])
    }
    $idx = Read-Host 'Pick'
    return $candidates[[int]$idx]
}

# ---------- Netbird helpers ----------
function Get-NetbirdArch {
    switch ($env:PROCESSOR_ARCHITECTURE) {
        'AMD64' { 'amd64' }
        'ARM64' { 'arm64' }
        'x86'   { '386'   }
        default { throw "unsupported arch $env:PROCESSOR_ARCHITECTURE" }
    }
}

function Get-NetbirdExe {
    $cmd = Get-Command netbird -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    if (Test-Path $NetbirdDefaultExe) { return $NetbirdDefaultExe }
    return $null
}

function Get-NetbirdCurrentVersion {
    $exe = Get-NetbirdExe
    if (-not $exe) { return $null }
    return ((& $exe version 2>$null) | Out-String).Trim()
}

# ---------- Main ----------
try {

$ver = if ($Version) { $Version.TrimStart('v') } else {
    try { (Invoke-RestMethod "https://api.github.com/repos/$NetbirdRepo/releases/latest").tag_name.TrimStart('v') }
    catch { throw 'cannot get latest version' }
}
if ($ver -notmatch '^\d+\.\d+\.\d+$') { throw "bad version: $ver" }

$current = Get-NetbirdCurrentVersion
$have    = if ($current) { $current } else { 'none' }
if ($current -eq $ver) { Write-Host "netbird $have is up to date"; return }
if (-not $env:NBUP_ELEVATED) { Write-Host "netbird $have -> $ver" }

# ---------- Elevation (only when not already admin) ----------
if (-not (Test-Admin)) {
    # A fresh name per run so a stale OK from an earlier run can never be mistaken for this one.
    $runId  = [guid]::NewGuid().ToString('N')
    $log    = Join-Path $env:ProgramData "netbird-update-$runId.log"
    $marker = "$log.done"
    # Single quotes inside the payload's single-quoted strings must be doubled.
    $qSelf   = $PSCommandPath -replace "'", "''"
    $qLog    = $log -replace "'", "''"
    $qMarker = $marker -replace "'", "''"
    $qVer    = $ver -replace "'", "''"

    # Pack the elevated-side logic as a base64 -EncodedCommand payload.
    # Avoids a temp wrapper file and its cleanup/leak edge cases.
    # The marker carries the outcome: an error thrown in the elevated child never reaches the
    # parent's exit code, so the child records OK/FAIL (and the error text in the log) itself.
    $payload = @"
`$ErrorActionPreference = 'Stop'
`$env:NBUP_ELEVATED = '1'
`$result = 'FAIL'
try {
    `$global:LASTEXITCODE = 0
    & '$qSelf' -Version '$qVer' *> '$qLog'
    if (`$LASTEXITCODE -eq 0) { `$result = 'OK' }
} catch {
    "error: `$(`$_.Exception.Message)" | Out-File -FilePath '$qLog' -Append -Encoding Unicode
} finally {
    # Write then rename so the parent never reads a half-written marker.
    `$result | Out-File -FilePath '$qMarker.tmp' -Encoding ascii
    Move-Item -Force -LiteralPath '$qMarker.tmp' -Destination '$qMarker'
}
"@
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($payload))

    # Use the same PowerShell exe that launched this script (powershell.exe vs pwsh.exe).
    $psExe = (Get-Process -Id $PID).Path

    # Strategy:
    #   - admin in Administrators + not SSH + no -AdminUser -> UAC consent popup
    #   - otherwise -> runas to a different admin account (terminal password prompt)
    $useUac = (-not $AdminUser) -and (-not (Test-SshSession)) -and (Test-CurrentUserInAdmins)

    if ($useUac) {
        Write-Host 'elevating (UAC)'
        try {
            Start-Process -FilePath $psExe -Verb RunAs -WindowStyle Hidden `
                          -ArgumentList "-NoProfile -ExecutionPolicy Bypass -EncodedCommand $encoded"
        } catch {
            throw "UAC denied or failed: $($_.Exception.Message)"
        }
    } else {
        if (-not $AdminUser) { $AdminUser = Find-AdminUser }
        Write-Host "elevating via $AdminUser"
        & runas.exe "/user:$AdminUser" "`"$psExe`" -NoProfile -ExecutionPolicy Bypass -EncodedCommand $encoded"
        if ($LASTEXITCODE -ne 0) {
            throw "runas failed (exit $LASTEXITCODE)"
        }
    }

    $deadline = (Get-Date).AddMinutes($ElevationTimeoutMin)
    while (-not (Test-Path $marker) -and (Get-Date) -lt $deadline) {
        Start-Sleep -Milliseconds 300
    }
    $finished = Test-Path $marker
    if (Test-Path $log) { Get-Content $log }
    if (-not $finished) {
        # The elevated child may still be running, so leave its log and marker alone.
        throw "timed out after $ElevationTimeoutMin min, job may still run, see $log"
    }
    $outcome = (Get-Content $marker -ErrorAction SilentlyContinue | Select-Object -First 1)
    Remove-Item $log, $marker -ErrorAction SilentlyContinue
    if ($outcome -ne 'OK') { exit 1 }
    return
}

# ---------- Running elevated: install ----------
$arch = Get-NetbirdArch
$url  = "https://github.com/$NetbirdRepo/releases/download/v$ver/netbird_installer_${ver}_windows_${arch}.exe"
$dest = Join-Path $env:TEMP "netbird_installer_${ver}.exe"

try {
    try { Invoke-WebRequest -Uri $url -OutFile $dest -UseBasicParsing } catch { throw "download failed: $url" }

    # Installer is Authenticode-signed by NetBird GmbH; refuse anything that does not validate.
    $sig = Get-AuthenticodeSignature -FilePath $dest
    if ($sig.Status -ne 'Valid') {
        throw "signature is $($sig.Status)"
    }
    if (-not $sig.SignerCertificate -or $sig.SignerCertificate.Subject -notmatch '(^|,\s*)O=NetBird GmbH(\s*,|$)' -or
        $sig.SignerCertificate.Subject -notmatch '(^|,\s*)CN=NetBird GmbH(\s*,|$)') {
        throw "not signed by NetBird GmbH ($($sig.SignerCertificate.Subject))"
    }
    Write-Host 'verified signature'

    $proc = Start-Process -FilePath $dest -ArgumentList '/S' -Wait -PassThru
    if ($proc.ExitCode -ne 0) {
        throw "installer exit code $($proc.ExitCode)"
    }
} finally {
    Remove-Item $dest -Force -ErrorAction SilentlyContinue
}

$installed = Get-NetbirdCurrentVersion
if ($installed -ne $ver) {
    throw "version is $(if ($installed) { $installed } else { 'unknown' }), want $ver"
}
Write-Host "done: netbird $installed"

} catch {
    Write-Host "error: $($_.Exception.Message)"
    exit 1
}

#Requires -Version 5.1
param([string]$AdminUser)
$ErrorActionPreference = 'Stop'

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
            throw @"
Current user $current is already a member of Administrators, but this session is not elevated.
runas cannot elevate self. Options:
  - Run from an already-elevated PowerShell (Run as administrator)
  - Run via SSH (OpenSSH gives Administrators members a full token by default)
  - Pre-register a scheduled task with highest privileges and trigger it from here
"@
        }
        throw 'No usable admin account found. Pass -AdminUser <DOMAIN\user> explicitly.'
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
        default { throw "Unsupported architecture: $env:PROCESSOR_ARCHITECTURE" }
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

    # Pack the elevated-side logic as a base64 -EncodedCommand payload.
    # Avoids a temp wrapper file and its cleanup/leak edge cases.
    # The marker carries the outcome: an error thrown in the elevated child never reaches the
    # parent's exit code, so the child records OK/FAIL (and the error text in the log) itself.
    $payload = @"
`$ErrorActionPreference = 'Stop'
`$result = 'FAIL'
try {
    & '$qSelf' *> '$qLog'
    `$result = 'OK'
} catch {
    `$_ | Out-String | Out-File -FilePath '$qLog' -Append -Encoding Unicode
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
        Write-Host 'You are an admin but this session is not elevated. Triggering UAC consent...'
        try {
            Start-Process -FilePath $psExe -Verb RunAs -WindowStyle Hidden `
                          -ArgumentList "-NoProfile -ExecutionPolicy Bypass -EncodedCommand $encoded"
        } catch {
            throw "UAC consent was denied or failed: $_"
        }
    } else {
        if (-not $AdminUser) { $AdminUser = Find-AdminUser }
        Write-Host "Elevating via $AdminUser. runas will prompt for that account's password..."
        & runas.exe "/user:$AdminUser" "`"$psExe`" -NoProfile -ExecutionPolicy Bypass -EncodedCommand $encoded"
        if ($LASTEXITCODE -ne 0) {
            Write-Host "runas failed (exit code $LASTEXITCODE)."
            exit 1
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
        Write-Host "Elevated update did not finish within $ElevationTimeoutMin minutes (UAC/password prompt not answered, or the update is still running). Check the Netbird service state and $log before retrying."
        exit 1
    }
    $outcome = (Get-Content $marker -ErrorAction SilentlyContinue | Select-Object -First 1)
    Remove-Item $log, $marker -ErrorAction SilentlyContinue
    if ($outcome -ne 'OK') {
        Write-Host 'Elevated update failed (see output above).'
        exit 1
    }
    return
}

# ---------- Main: running elevated, update Netbird ----------
$arch      = Get-NetbirdArch
$latestTag = (Invoke-RestMethod "https://api.github.com/repos/$NetbirdRepo/releases/latest").tag_name
$ver       = $latestTag.TrimStart('v')

$current        = Get-NetbirdCurrentVersion
$currentDisplay = if ($current) { $current } else { 'not installed' }

Write-Host "current = $currentDisplay"
Write-Host "latest  = $ver"
if ($current -eq $ver) { Write-Host 'up to date'; return }

$url  = "https://github.com/$NetbirdRepo/releases/download/$latestTag/netbird_installer_${ver}_windows_${arch}.exe"
$dest = Join-Path $env:TEMP "netbird_installer_${ver}.exe"

try {
    Invoke-WebRequest -Uri $url -OutFile $dest -UseBasicParsing

    # Installer is Authenticode-signed by NetBird GmbH; refuse anything that does not validate.
    $sig = Get-AuthenticodeSignature -FilePath $dest
    if ($sig.Status -ne 'Valid') {
        throw "Installer signature is not valid (status: $($sig.Status)); aborting before install."
    }
    if (-not $sig.SignerCertificate -or $sig.SignerCertificate.Subject -notmatch '(^|,\s*)O=NetBird GmbH(\s*,|$)' -or
        $sig.SignerCertificate.Subject -notmatch '(^|,\s*)CN=NetBird GmbH(\s*,|$)') {
        throw "Installer is not signed by NetBird GmbH (signer: $($sig.SignerCertificate.Subject)); aborting before install."
    }

    $proc = Start-Process -FilePath $dest -ArgumentList '/S' -Wait -PassThru
    if ($proc.ExitCode -ne 0) {
        throw "Installer exited with code $($proc.ExitCode)."
    }
} finally {
    Remove-Item $dest -Force -ErrorAction SilentlyContinue
}

$installed = Get-NetbirdCurrentVersion
if ($installed -ne $ver) {
    throw "Installed version is '$installed', expected '$ver'."
}
Write-Host "installed $installed"

# test-web/scripts/win_11.launcher.ps1
# ============================================================
# CONFIGURATION
# ============================================================

# Credentials are hardcoded below (no prompts). Replace the two PASTE_ values.
$ErrorActionPreference = 'Stop'
# Put real values here ONLY in a local copy that is never committed: a PAT with
# Actions access in git history is a leaked token, even in a private repo.
$GitHubToken = 'PASTE_GITHUB_PAT_HERE'
$RdpPassword = 'PASTE_RDP_PASSWORD_HERE'   # must exactly match repository secret VNC_PASSWORD

$Repository = 'AmrUser-48/test-web'
$Workflow   = 'win_11.yml'
$Branch     = 'main'

$DesktopWidth  = 1024
$DesktopHeight = 768
$ColorDepth    = 15

$RunDiscoveryTimeoutMinutes = 5
$TailscaleTimeoutMinutes    = 15
$RdpTimeoutMinutes          = 5

# Hard cap on every GitHub API call so a stalled HTTP request can never block
# forever. (Invoke-RestMethod has no default timeout.)
$GitHubTimeoutSec = 30

# Tailscale hostname configured by .github/workflows/win_11.yml. If an old
# offline node still holds the name, Tailscale renames this runner to
# win-runner-1, win-runner-2, ... which is matched too.
$RunnerHostName = 'win-runner'

$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

if ([string]::IsNullOrWhiteSpace($GitHubToken) -or $GitHubToken -like 'PASTE_*') {
    throw 'A GitHub PAT is required.'
}
if ([string]::IsNullOrWhiteSpace($RdpPassword) -or $RdpPassword.Length -lt 8) {
    throw 'RDP password must be at least 8 characters and must match VNC_PASSWORD.'
}
if ($RdpPassword -match '[\s"]') {
    throw 'RDP password cannot contain spaces or double quotes; win_11.yml rejects them.'
}

$Headers = @{
    Authorization          = "Bearer $GitHubToken"
    Accept                 = 'application/vnd.github+json'
    'X-GitHub-Api-Version' = '2022-11-28'
    'User-Agent'           = 'Windows-RDP-Launcher'
}
$Api = "https://api.github.com/repos/$Repository"
$WorkflowUrl = "$Api/actions/workflows/$Workflow"
if ($Workflow -ne 'win_11.yml' -or $Branch -ne 'main') {
    throw 'This launcher is pinned to win_11.yml on main.'
}
$Mstsc = "$env:WINDIR\System32\mstsc.exe"
if (-not (Test-Path -LiteralPath $Mstsc)) { throw 'mstsc.exe was not found.' }

# ============================================================
# WINDOWS CREDENTIAL MANAGER
# ============================================================

if (-not ('RdpCredentialStore' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Runtime.InteropServices.ComTypes;
using System.Text;

public static class RdpCredentialStore
{
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct CREDENTIAL
    {
        public UInt32 Flags;
        public UInt32 Type;
        public string TargetName;
        public string Comment;
        public System.Runtime.InteropServices.ComTypes.FILETIME LastWritten;
        public UInt32 CredentialBlobSize;
        public IntPtr CredentialBlob;
        public UInt32 Persist;
        public UInt32 AttributeCount;
        public IntPtr Attributes;
        public string TargetAlias;
        public string UserName;
    }

    [DllImport("Advapi32.dll", EntryPoint = "CredWriteW", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern bool CredWrite(ref CREDENTIAL credential, UInt32 flags);

    public static void Save(string target, string username, string password)
    {
        byte[] blob = Encoding.Unicode.GetBytes(password);
        IntPtr buffer = IntPtr.Zero;
        try
        {
            buffer = Marshal.AllocHGlobal(blob.Length);
            Marshal.Copy(blob, 0, buffer, blob.Length);
            CREDENTIAL credential = new CREDENTIAL();
            credential.Flags = 0;
            credential.Type = 1;
            credential.TargetName = target;
            credential.Comment = "Temporary GitHub Actions RDP runner";
            credential.CredentialBlobSize = (UInt32)blob.Length;
            credential.CredentialBlob = buffer;
            credential.Persist = 2;
            credential.AttributeCount = 0;
            credential.Attributes = IntPtr.Zero;
            credential.TargetAlias = null;
            credential.UserName = username;
            if (!CredWrite(ref credential, 0))
                throw new Win32Exception(Marshal.GetLastWin32Error());
        }
        finally
        {
            if (buffer != IntPtr.Zero)
            {
                Array.Clear(blob, 0, blob.Length);
                Marshal.Copy(blob, 0, buffer, blob.Length);
                Marshal.FreeHGlobal(buffer);
            }
        }
    }
}
'@
}

# ============================================================
# GITHUB API
# ============================================================

function Get-WorkflowRuns {
    Invoke-RestMethod -Uri "$WorkflowUrl/runs?branch=$Branch&event=workflow_dispatch&per_page=20" -Headers $Headers -Method Get -TimeoutSec $GitHubTimeoutSec
}

function Get-WorkflowState {
    for ($Attempt = 1; $Attempt -le 3; $Attempt++) {
        try {
            return Invoke-RestMethod -Uri "$Api/actions/runs/$RunId" -Headers $Headers -Method Get -TimeoutSec $GitHubTimeoutSec
        } catch {
            if ($Attempt -eq 3) { throw "Could not check GitHub workflow status: $($_.Exception.Message)" }
            Start-Sleep -Seconds 2
        }
    }
}

function Show-WorkflowFailure {
    param($RunState)
    Write-Host ''
    Write-Host "WORKFLOW FINISHED: $($RunState.conclusion)" -ForegroundColor Red
    if ($RunState.html_url) { Write-Host "Workflow URL: $($RunState.html_url)" -ForegroundColor Yellow }
    try {
        $JobsResponse = Invoke-RestMethod -Uri "$Api/actions/runs/$RunId/jobs?per_page=100" -Headers $Headers -Method Get -TimeoutSec $GitHubTimeoutSec
        foreach ($Job in @($JobsResponse.jobs)) {
            if ($Job.conclusion -in @('failure', 'timed_out', 'cancelled', 'action_required')) {
                Write-Host "Failed job: $($Job.name) [$($Job.conclusion)]" -ForegroundColor Red
            }
            foreach ($Step in @($Job.steps)) {
                if ($Step.conclusion -in @('failure', 'timed_out', 'cancelled', 'action_required')) {
                    Write-Host "  Failed step: $($Step.name) [$($Step.conclusion)]" -ForegroundColor Red
                }
            }
        }
    } catch {
        Write-Host "Could not retrieve job details: $($_.Exception.Message)" -ForegroundColor Yellow
    }
    Write-Host ''
}

function Assert-WorkflowActive {
    $RunState = Get-WorkflowState
    if ($RunState.status -eq 'completed') {
        if ($RunState.conclusion -ne 'success') {
            Show-WorkflowFailure -RunState $RunState
            throw "GitHub Actions workflow $RunId failed: $($RunState.conclusion)"
        }
        throw "Workflow $RunId completed before the remote services became available. The runner may already have shut down."
    }
}

function Find-Executable {
    param([string[]]$Paths)
    foreach ($Path in $Paths) {
        if (Test-Path -LiteralPath $Path) { return (Resolve-Path -LiteralPath $Path).Path }
    }
    return $null
}

function ConvertTo-DateTimeOffset {
    param([string]$Value)
    # GitHub timestamps are ISO-8601 UTC ("...Z"). Parse explicitly as UTC;
    # [DateTime] would shift a 'Z' value into local time and break comparisons.
    if ([string]::IsNullOrWhiteSpace($Value)) { return [DateTimeOffset]::MinValue }
    $Result = [DateTimeOffset]::MinValue
    if ([DateTimeOffset]::TryParse($Value, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AssumeUniversal, [ref]$Result)) {
        return $Result.ToUniversalTime()
    }
    return [DateTimeOffset]::MinValue
}

# ============================================================
# CHECK LOCAL TOOLS AND GITHUB
# ============================================================

Write-Host 'Checking GitHub access...'
try {
    Invoke-RestMethod -Uri 'https://api.github.com/user' -Headers $Headers -Method Get -TimeoutSec $GitHubTimeoutSec | Out-Null
} catch {
    throw "GitHub authentication failed. Verify the PAT is valid and has Actions read/write access to $Repository. $($_.Exception.Message)"
}

# workflow_dispatch can only target a ref that exists on GitHub.
$BranchRef = [uri]::EscapeDataString($Branch)
try {
    Invoke-RestMethod -Uri "$Api/git/ref/heads/$BranchRef" -Headers $Headers -Method Get -TimeoutSec $GitHubTimeoutSec | Out-Null
} catch {
    throw "Branch '$Branch' does not exist on GitHub. Push it first: git push -u origin $Branch"
}

$Tailscale = Find-Executable @(
    "$env:ProgramFiles\Tailscale\tailscale.exe",
    "${env:ProgramFiles(x86)}\Tailscale\tailscale.exe",
    "$env:LOCALAPPDATA\Tailscale\tailscale.exe"
)
if (-not $Tailscale) { throw 'Tailscale executable not found.' }

# ============================================================
# DISPATCH WORKFLOW
# ============================================================

Write-Host 'Recording existing workflow runs...'
$ExistingRuns = @((Get-WorkflowRuns).workflow_runs | ForEach-Object { [string]$_.id })
$DispatchTime = [DateTimeOffset]::UtcNow

Write-Host 'Starting Windows Server workflow...'
$Body = @{ ref = $Branch } | ConvertTo-Json
Invoke-RestMethod -Uri "$WorkflowUrl/dispatches" -Headers $Headers -Method Post -ContentType 'application/json' -Body $Body -TimeoutSec $GitHubTimeoutSec | Out-Null

Write-Host 'Waiting for GitHub to create the runner...'
$Run = $null
$Deadline = (Get-Date).AddMinutes($RunDiscoveryTimeoutMinutes)
while ((Get-Date) -lt $Deadline -and -not $Run) {
    Start-Sleep -Seconds 4
    $Runs = Get-WorkflowRuns
    $Run = $Runs.workflow_runs |
        Where-Object {
            ([string]$_.id -notin $ExistingRuns) -and
            ($_.event -eq 'workflow_dispatch') -and
            ($_.head_branch -eq $Branch) -and
            ((ConvertTo-DateTimeOffset ([string]$_.created_at)) -ge $DispatchTime.AddSeconds(-10))
        } |
        Sort-Object { ConvertTo-DateTimeOffset ([string]$_.created_at) } -Descending |
        Select-Object -First 1
}
if (-not $Run) { throw 'Could not identify the newly started workflow run.' }

$RunId = [string]$Run.id
# The workflow joins Tailscale as a FIXED hostname (win_11.yml:
# tailscale/github-action@v4, hostname: win-runner). It is NOT derived from
# $RunId. A stale offline node can make this runner become win-runner-1, etc.
$HostName = $RunnerHostName
Write-Host "Workflow run: $RunId"
Write-Host "Waiting for Tailscale device: $HostName"
Assert-WorkflowActive

# ============================================================
# DISCOVER RUNNER TAILSCALE IP
# ============================================================

$RemoteIp = $null
$RemoteNames = @()
$Deadline = (Get-Date).AddMinutes($TailscaleTimeoutMinutes)
while ((Get-Date) -lt $Deadline -and -not $RemoteIp) {
    Assert-WorkflowActive
    Start-Sleep -Seconds 5
    try {
        $StatusText = & $Tailscale status --json 2>$null
        $Status = ($StatusText -join [Environment]::NewLine) | ConvertFrom-Json
        foreach ($Peer in $Status.Peer.PSObject.Properties) {
            $Device = $Peer.Value

            # Match the fixed workflow hostname 'win-runner' and, if a stale
            # offline node holds the name, Tailscale's renamed 'win-runner-1',
            # 'win-runner-2', ... Check both HostName and the MagicDNS label.
            $ShortNames = @($Device.HostName, (([string]$Device.DNSName -split '\.')[0])) |
                Where-Object { -not [string]::IsNullOrWhiteSpace($_) }
            $NameMatches = @($ShortNames | Where-Object { $_ -eq $HostName -or $_ -like "$HostName-*" }).Count -gt 0

            if ($NameMatches -and $Device.Online) {
                $Ips = @($Device.TailscaleIPs) | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) }
                # Prefer IPv4; the runner firewall allows the Tailscale IPv4 range.
                $Ipv4 = @($Ips | Where-Object { [string]$_ -match '^\d{1,3}(\.\d{1,3}){3}$' }) | Select-Object -First 1
                $Chosen = if ($Ipv4) { [string]$Ipv4 } elseif (@($Ips).Count -gt 0) { [string](@($Ips)[0]) } else { $null }
                if ($Chosen) {
                    $RemoteIp = $Chosen
                    $RemoteNames = (@($ShortNames) + @(([string]$Device.DNSName).TrimEnd('.'))) |
                        Where-Object { -not [string]::IsNullOrWhiteSpace($_) } |
                        Select-Object -Unique
                    break
                }
            }
        }
    } catch {
        # Tailscale may not have received the peer yet.
    }
}
Assert-WorkflowActive
if (-not $RemoteIp) { throw 'Timed out waiting for the Windows runner in Tailscale.' }
Write-Host "Runner found at $RemoteIp."

# mstsc looks up the saved RDP password by the address written in the .rdp
# file. Windows already remembers this runner under its Tailscale name
# (win-runner - see runneradmin.RDP), while every runner gets a new IP, so an
# IP-based connection never matches that entry. Prefer the remembered name,
# but only if it resolves to the runner discovered above: a stale offline node
# can hold the name. Otherwise fall back to the IP.
$RdpAddress = $RemoteIp
$RdpNames = @()
foreach ($Name in (@($HostName) + @($RemoteNames) |
        Where-Object { -not [string]::IsNullOrWhiteSpace($_) } |
        Select-Object -Unique)) {
    try {
        $Resolved = @([System.Net.Dns]::GetHostAddresses($Name) | ForEach-Object { $_.IPAddressToString })
    } catch {
        continue
    }
    if ($Resolved -contains $RemoteIp) {
        $RdpNames += $Name
        if ($RdpAddress -eq $RemoteIp) { $RdpAddress = $Name }
    }
}
if ($RdpAddress -eq $RemoteIp) {
    Write-Host "No Tailscale name resolves to $RemoteIp; connecting by IP."
} else {
    Write-Host "Connecting as '$RdpAddress' (resolves to $RemoteIp) so the remembered RDP password is reused."
}

# ============================================================
# TCP READINESS
# ============================================================

function Test-TcpPort {
    param([string]$Address, [int]$Port, [int]$TimeoutMilliseconds = 2500)
    $Client = $null
    $Async = $null
    try {
        $Client = New-Object System.Net.Sockets.TcpClient
        $Async = $Client.BeginConnect($Address, $Port, $null, $null)
        if (-not $Async.AsyncWaitHandle.WaitOne($TimeoutMilliseconds, $false)) { return $false }
        $Client.EndConnect($Async)
        return $true
    } catch {
        return $false
    } finally {
        if ($Client) { $Client.Close() }
        if ($Async) { $Async.AsyncWaitHandle.Close() }
    }
}

Write-Host 'Waiting for Remote Desktop on TCP 3389...'
$RdpReady = $false
$Deadline = (Get-Date).AddMinutes($RdpTimeoutMinutes)
while ((Get-Date) -lt $Deadline -and -not $RdpReady) {
    Assert-WorkflowActive
    $RdpReady = Test-TcpPort -Address $RemoteIp -Port 3389
    if (-not $RdpReady) { Start-Sleep -Seconds 2 }
}
Assert-WorkflowActive
if (-not $RdpReady) { throw 'RDP port 3389 did not become available before the timeout.' }

# ============================================================
# SAVE CREDENTIAL AND LAUNCH RDP IMMEDIATELY
# ============================================================

$RdpUsername = '.\runneradmin'
$CredTargets = @(
    "TERMSRV/$RdpAddress"
    "TERMSRV/$RemoteIp"
) + @($RdpNames | ForEach-Object { "TERMSRV/$_" })
$CredTargets = @($CredTargets | Select-Object -Unique)

# Some client policies make Windows ignore saved RDP passwords entirely.
foreach ($PolicyRoot in @(
    'HKLM:\SOFTWARE\Policies\Microsoft\Windows NT\Terminal Services',
    'HKCU:\SOFTWARE\Policies\Microsoft\Windows NT\Terminal Services'
)) {
    $Policy = Get-ItemProperty -Path $PolicyRoot -Name DisablePasswordSaving -ErrorAction SilentlyContinue
    if ($Policy -and $Policy.DisablePasswordSaving -eq 1) {
        Write-Warning "$PolicyRoot has DisablePasswordSaving=1; saved RDP credentials will be ignored."
    }
}
if ((Get-ItemProperty 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\CredentialsDelegation' -Name RestrictCredentialsDelegation -ErrorAction SilentlyContinue).RestrictCredentialsDelegation -eq 1) {
    $AllowSaved = (Get-ItemProperty 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\CredentialsDelegation' -Name AllowSavedCredentials -ErrorAction SilentlyContinue).AllowSavedCredentials
    if ($AllowSaved -ne 1) {
        Write-Warning 'Credential delegation policy is on and saved credentials are not allowed; RDP will prompt for the password.'
    }
}

# Saved passwords are NOT used for RDP servers that only offer NTLM/self-signed
# certificate authentication (the runner) unless this policy lists the target.
# Without it mstsc silently ignores the saved credential and asks for the password.
$NtlmOnlyKey = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\CredentialsDelegation\AllowSavedCredentialsWhenNTLMOnly'
$NtlmOnlyAllowed = $false
if (Test-Path -LiteralPath $NtlmOnlyKey) {
    $NtlmOnlyItem = Get-Item -LiteralPath $NtlmOnlyKey
    foreach ($ValueName in $NtlmOnlyItem.GetValueNames()) {
        $Entry = [string]$NtlmOnlyItem.GetValue($ValueName)
        if ($Entry -eq 'TERMSRV/*' -or $Entry -eq "TERMSRV/$RdpAddress") { $NtlmOnlyAllowed = $true }
    }
}
if (-not $NtlmOnlyAllowed) {
    Write-Warning "Windows is not set to use saved passwords for TERMSRV/$RdpAddress (NTLM-only server). Remote Desktop will probably ask for the password. Fix once, from an elevated PowerShell: .\scripts\enable-rdp-saved-credentials.ps1"
}
try {
    $DeviceGuard = Get-CimInstance -Namespace 'root\Microsoft\Windows\DeviceGuard' -ClassName Win32_DeviceGuard -ErrorAction Stop
    if (@($DeviceGuard.SecurityServicesRunning) -contains 1) {
        Write-Warning 'Windows Credential Guard is running; it blocks saved RDP credentials for NTLM-only servers, so the password prompt cannot be avoided on this PC unless Credential Guard is disabled.'
    }
} catch {
    # Device Guard info not available on this edition; nothing to report.
}

# mstsc looks up a Domain credential (cmdkey /add). A Generic credential is not
# always used, which is why the password prompt kept appearing. Store Domain first.
# mstsc may look the password up under the name in the .rdp file, under the
# IP, or under the name the IP reverse-resolves to. Save every variant so the
# lookup always hits an entry.
foreach ($CredTarget in $CredTargets) {
    cmdkey.exe /delete:$CredTarget 2>$null | Out-Null
    $TargetSaved = $false
    foreach ($CredKind in @('/add', '/generic')) {
        $CmdKeyOutput = cmdkey.exe "$($CredKind):$CredTarget" /user:$RdpUsername /pass:$RdpPassword 2>&1 | Out-String
        if ($LASTEXITCODE -eq 0) { $TargetSaved = $true; break }
        Write-Warning ("cmdkey {0} failed for {1}: {2}" -f $CredKind, $CredTarget, $CmdKeyOutput.Trim())
    }
    if (-not $TargetSaved) {
        try {
            [RdpCredentialStore]::Save($CredTarget, $RdpUsername, $RdpPassword)
            $TargetSaved = $true
            Write-Warning "Saved credential for $CredTarget via CredWrite fallback (Generic type)."
        } catch {
            Write-Warning "Could not save RDP credential for ${CredTarget}; Remote Desktop may prompt for the password. $($_.Exception.Message)"
        }
    }
    if ($TargetSaved) { Write-Host "RDP credential saved for $CredTarget (user $RdpUsername)." }
}

# Verify the entries mstsc may look up actually exist.
foreach ($CredTarget in $CredTargets) {
    if ((cmdkey.exe /list:$CredTarget 2>&1 | Out-String) -notmatch [regex]::Escape($CredTarget)) {
        Write-Warning "Credential $CredTarget was not found after saving; Remote Desktop may prompt."
    }
}

$RdpFile = Join-Path $env:TEMP "github-runner-$RunId.rdp"
$RdpSettings = @(
    "full address:s:$RdpAddress"
    "username:s:$RdpUsername"
    'screen mode id:i:1'
    "desktopwidth:i:$DesktopWidth"
    "desktopheight:i:$DesktopHeight"
    "session bpp:i:$ColorDepth"
    'use multimon:i:0'
    'span monitors:i:0'
    'smart sizing:i:0'
    'prompt for credentials:i:0'
    'promptcredentialonce:i:0'
    'authentication level:i:0'
    'enablecredsspsupport:i:1'
    'redirectclipboard:i:1'
    'redirectprinters:i:0'
    'redirectdrives:i:0'
    'redirectsmartcards:i:0'
    'gatewayusagemethod:i:0'
    'compression:i:1'
)

# Embed the password in the .rdp file itself (DPAPI, current user) so the
# connection still logs in if Credential Manager lookups are ignored.
try {
    Add-Type -AssemblyName System.Security -ErrorAction Stop
    $PlainBytes = [System.Text.Encoding]::Unicode.GetBytes($RdpPassword)
    $ProtectedBytes = [System.Security.Cryptography.ProtectedData]::Protect(
        $PlainBytes, $null, [System.Security.Cryptography.DataProtectionScope]::CurrentUser)
    $RdpSettings += ('password 51:b:' + (($ProtectedBytes | ForEach-Object { $_.ToString('X2') }) -join ''))
} catch {
    Write-Warning "Could not embed the RDP password in the .rdp file: $($_.Exception.Message)"
}
$RdpSettings | Set-Content -LiteralPath $RdpFile -Encoding ASCII

Assert-WorkflowActive
Write-Host ''
if ($RdpAddress -ne $RemoteIp) { Write-Host "RDP: $RdpAddress ($RemoteIp)" } else { Write-Host "RDP: $RdpAddress" }
Write-Host "Resolution: $DesktopWidth x $DesktopHeight"
Write-Host "Color depth: $ColorDepth-bit"
Write-Host 'Launching Remote Desktop now...'
Start-Process -FilePath $Mstsc -ArgumentList ('"' + $RdpFile + '"')

# ============================================================
# SHARED FOLDER
# ============================================================

# win_11.yml does not create an SMB share named \\runner\Shared.
# Its rclone setup mounts X: inside the remote runner; that drive is not
# exported to this local PC. Do not try to map a nonexistent SMB share.

Write-Host ''
Write-Host "Runner $RunId is ready."
if ($RdpAddress -ne $RemoteIp) { Write-Host "RDP address: $RdpAddress ($RemoteIp)" } else { Write-Host "RDP address: $RdpAddress" }
Write-Host 'Rclone X: drive: mounts inside the remote desktop automatically at RDP logon (it is not exported to this PC).'
Write-Host 'If X: is missing there, check C:\ProgramData\Rclone\rclone-bootstrap.log and rclone-mount.log on the runner.'
Write-Host 'The GitHub Actions job keeps the remote server running.'
# ============================================================
# CONFIGURATION
# ============================================================

$GitHubToken = 'PASTE_GITHUB_TOKEN'
$RdpPassword = 'PASTE_VNC_PASSWORD'

$Repository = 'AmrUser-48/test-web'
$Workflow   = 'windows_2.yml'
# Branch must exist on GitHub before dispatch (push it first).
$Branch     = 'winrun'

# Must match "hostname:" in the workflow. Fixed so the RDP credential target
# (TERMSRV/<name>) stays the same across runs instead of following the IP.
$StableHostName = 'win-runner'

$DesktopWidth  = 1024
$DesktopHeight = 768
$ColorDepth    = 16
$SharedDriveLetter = 'S'

$RunDiscoveryTimeoutMinutes = 5
$TailscaleTimeoutMinutes    = 15
$RdpTimeoutMinutes          = 5
$SmbTimeoutMinutes          = 3

$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

if ([string]::IsNullOrWhiteSpace($GitHubToken) -or $GitHubToken -like 'PASTE_*') {
    throw 'Set GitHubToken at the top of this script.'
}
# The RDP password is optional. When omitted, the script uses the credential
# already saved for the stable hostname (connect once and tick "Remember me").
$HasRdpPassword = -not [string]::IsNullOrWhiteSpace($RdpPassword) -and $RdpPassword -notlike 'PASTE_*'
if (-not $HasRdpPassword) {
    Write-Host 'No RdpPassword set; using the credential saved for the stable hostname.'
}
if ($SharedDriveLetter -notmatch '^[A-Z]$') {
    throw 'SharedDriveLetter must be one drive letter, A-Z.'
}

$Headers = @{
    Authorization          = "Bearer $GitHubToken"
    Accept                 = 'application/vnd.github+json'
    'X-GitHub-Api-Version' = '2022-11-28'
    'User-Agent'           = 'Windows-RDP-Launcher'
}
$Api = "https://api.github.com/repos/$Repository"
$WorkflowUrl = "$Api/actions/workflows/$Workflow"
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
    Invoke-RestMethod -Uri "$WorkflowUrl/runs?branch=$Branch&event=workflow_dispatch&per_page=20" -Headers $Headers -Method Get
}

function Get-WorkflowState {
    for ($Attempt = 1; $Attempt -le 3; $Attempt++) {
        try {
            return Invoke-RestMethod -Uri "$Api/actions/runs/$RunId" -Headers $Headers -Method Get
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
        $JobsResponse = Invoke-RestMethod -Uri "$Api/actions/runs/$RunId/jobs?per_page=100" -Headers $Headers -Method Get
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

# ============================================================
# CHECK LOCAL TOOLS AND GITHUB
# ============================================================

Write-Host 'Checking GitHub access...'
Invoke-RestMethod -Uri 'https://api.github.com/user' -Headers $Headers -Method Get | Out-Null

# workflow_dispatch can only target a ref that exists on GitHub.
$BranchRef = [uri]::EscapeDataString($Branch)
try {
    Invoke-RestMethod -Uri "$Api/git/ref/heads/$BranchRef" -Headers $Headers -Method Get | Out-Null
} catch {
    throw "Branch '$Branch' does not exist on GitHub. Push it first: git push -u origin $Branch"
}

$Tailscale = Find-Executable @(
    "$env:ProgramFiles\Tailscale\tailscale.exe",
    "$env:ProgramFiles(x86)\Tailscale\tailscale.exe",
    "$env:LOCALAPPDATA\Tailscale\tailscale.exe"
)
if (-not $Tailscale) { throw 'Tailscale executable not found.' }

# ============================================================
# DISPATCH WORKFLOW
# ============================================================

Write-Host 'Recording existing workflow runs...'
$ExistingRuns = @((Get-WorkflowRuns).workflow_runs | ForEach-Object { [string]$_.id })
$DispatchTime = [DateTime]::UtcNow

Write-Host 'Starting Windows Server workflow...'
$Body = @{ ref = $Branch } | ConvertTo-Json
Invoke-RestMethod -Uri "$WorkflowUrl/dispatches" -Headers $Headers -Method Post -ContentType 'application/json' -Body $Body | Out-Null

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
            ([DateTime]$_.created_at -ge $DispatchTime.AddSeconds(-10))
        } |
        Sort-Object created_at -Descending |
        Select-Object -First 1
}
if (-not $Run) { throw 'Could not identify the newly started workflow run.' }

$RunId = [string]$Run.id
$HostName = $StableHostName
Write-Host "Workflow run: $RunId"
Write-Host "Waiting for Tailscale device: $HostName"
Assert-WorkflowActive

# ============================================================
# DISCOVER RUNNER TAILSCALE IP
# ============================================================

$RemoteIp = $null
$RemoteHost = $null
$Deadline = (Get-Date).AddMinutes($TailscaleTimeoutMinutes)
while ((Get-Date) -lt $Deadline -and -not $RemoteIp) {
    Assert-WorkflowActive
    Start-Sleep -Seconds 5
    try {
        $StatusText = & $Tailscale status --json 2>$null
        $Status = ($StatusText -join [Environment]::NewLine) | ConvertFrom-Json
        foreach ($Peer in $Status.Peer.PSObject.Properties) {
            $Device = $Peer.Value
            # Also accept win-runner-1, win-runner-2, ... which Tailscale assigns
            # when a non-ephemeral key leaves the old node holding the name.
            if ($Device.HostName -like "$HostName*" -or $Device.DNSName -like "$HostName.*") {
                if ($Device.Online -and @($Device.TailscaleIPs).Count -gt 0) {
                    $RemoteIp = [string]$Device.TailscaleIPs[0]
                    $RemoteHost = ([string]$Device.DNSName).TrimEnd('.')
                    if ([string]::IsNullOrWhiteSpace($RemoteHost)) { $RemoteHost = [string]$Device.HostName }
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
if ([string]::IsNullOrWhiteSpace($RemoteHost)) { $RemoteHost = $HostName }
Write-Host "Runner found at $RemoteIp ($RemoteHost)."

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
$CredTarget  = "TERMSRV/$RemoteHost"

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

if ($HasRdpPassword) {
    # mstsc looks up a Domain credential (cmdkey /add). A Generic credential is not
    # always used, which is why the password prompt kept appearing. Store Domain first.
    # The target is the stable hostname, so this normally only changes the first time
    # or when the password changes.
    $CredSaved = $false
    cmdkey.exe /delete:$CredTarget 2>$null | Out-Null
    foreach ($CredKind in @('/add', '/generic')) {
        $CmdKeyOutput = cmdkey.exe "$($CredKind):$CredTarget" /user:$RdpUsername /pass:$RdpPassword 2>&1 | Out-String
        if ($LASTEXITCODE -eq 0) { $CredSaved = $true; break }
        Write-Warning ("cmdkey {0} failed: {1}" -f $CredKind, $CmdKeyOutput.Trim())
    }
    if (-not $CredSaved) {
        try {
            [RdpCredentialStore]::Save($CredTarget, $RdpUsername, $RdpPassword)
            $CredSaved = $true
            Write-Warning 'Saved credential via CredWrite fallback (Generic type).'
        } catch {
            Write-Warning "Could not save RDP credentials; Remote Desktop may prompt for the password. $($_.Exception.Message)"
        }
    }
    if ($CredSaved) { Write-Host "RDP credential saved for $CredTarget (user $RdpUsername)." }
} else {
    Write-Host "No RdpPassword supplied; reusing the saved credential for $CredTarget."
}

# Verify the entry mstsc will look up actually exists.
if ((cmdkey.exe /list:$CredTarget 2>&1 | Out-String) -notmatch [regex]::Escape($CredTarget)) {
    Write-Warning "No saved credential for $CredTarget. Set RdpPassword once, or connect once and tick 'Remember me'."
}

$RdpFile = Join-Path $env:TEMP "github-runner-$RunId.rdp"
$RdpSettings = @(
    "full address:s:$RemoteHost"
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
$RdpSettings | Set-Content -LiteralPath $RdpFile -Encoding ASCII

Assert-WorkflowActive
Write-Host ''
Write-Host "RDP: $RemoteIp"
Write-Host "Resolution: $DesktopWidth x $DesktopHeight"
Write-Host "Color depth: $ColorDepth-bit"
Write-Host 'Launching Remote Desktop now...'
Start-Process -FilePath $Mstsc -ArgumentList ('"' + $RdpFile + '"')

# ============================================================
# MAP RUNNER SHARED FOLDER (NON-FATAL TO RDP)
# ============================================================

$DriveName = $SharedDriveLetter
$DriveMap = $DriveName + ':'
$DriveRoot = $DriveMap + '\'
$SharePath = "\\$RemoteHost\Shared"
$SmbMapped = $false

Write-Host "Mapping $SharePath to $DriveRoot..."

if (-not $HasRdpPassword) {
    Write-Host 'Skipping Shared folder mapping: no RdpPassword set (credential-reuse mode).'
} else {
try {
    Write-Host 'Waiting briefly for the optional Shared folder service on TCP 445...'
    $SmbReady = $false
    $Deadline = (Get-Date).AddMinutes($SmbTimeoutMinutes)
    while ((Get-Date) -lt $Deadline -and -not $SmbReady) {
        $SmbReady = Test-TcpPort -Address $RemoteIp -Port 445
        if (-not $SmbReady) { Start-Sleep -Seconds 2 }
    }
    if (-not $SmbReady) {
        throw 'SMB port 445 did not become available before the timeout.'
    }

$ExistingMapping = Get-SmbMapping -LocalPath $DriveMap -ErrorAction SilentlyContinue
if ($ExistingMapping) {
    if ($ExistingMapping.RemotePath -notmatch '^\\\\(?:100\.|win-runner|github-winserver-)') {
        throw "Drive $DriveRoot is already mapped to $($ExistingMapping.RemotePath). Change SharedDriveLetter or remove that mapping first."
    }
    Remove-SmbMapping -LocalPath $DriveMap -Force -UpdateProfile -ErrorAction Stop
}

$ExistingDrive = Get-PSDrive -Name $DriveName -ErrorAction SilentlyContinue
if ($ExistingDrive -and -not $ExistingMapping) {
    throw "Drive $DriveRoot is already in use by $($ExistingDrive.Root). Change SharedDriveLetter."
}

$SmbSecurePassword = ConvertTo-SecureString $RdpPassword -AsPlainText -Force
$SmbCredential = New-Object System.Management.Automation.PSCredential('.\runneradmin', $SmbSecurePassword)

New-PSDrive -Name $DriveName -PSProvider FileSystem -Root $SharePath -Credential $SmbCredential -Persist -Scope Global | Out-Null
if (-not (Test-Path -LiteralPath $DriveRoot)) {
    throw "The SMB drive was mapped but cannot be accessed: $DriveRoot"
}
$SmbMapped = $true
Start-Process -FilePath "$env:WINDIR\explorer.exe" -ArgumentList $DriveRoot
Write-Host "Runner Shared folder mapped to $DriveRoot."
} catch {
    Write-Warning "RDP is running, but the Shared folder could not be mapped: $($_.Exception.Message)"
    Write-Warning "You can still connect to the runner using the RDP window."
}
}

Write-Host ''
Write-Host "Runner $RunId is ready."
Write-Host "RDP address: $RemoteIp"
Write-Host "Shared drive: $(if ($SmbMapped) { $DriveRoot } else { 'not mapped' })"
Write-Host 'The GitHub Actions job keeps the remote server running.'

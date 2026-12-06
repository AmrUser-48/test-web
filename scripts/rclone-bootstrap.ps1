# Background rclone installer and X: drive setup.
# Install and download work happens detached so it cannot delay RDP startup.
# The mount itself runs from runneradmin's interactive logon session.

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$Root = Join-Path $env:ProgramData 'Rclone'
$LogPath = Join-Path $Root 'rclone-bootstrap.log'
New-Item -ItemType Directory -Path $Root -Force | Out-Null

function Write-Log {
    param([string]$Message)
    $line = '[{0}] {1}{2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message, [Environment]::NewLine
    [System.IO.File]::AppendAllText($LogPath, $line, (New-Object System.Text.UTF8Encoding($false)))
}

function Protect-File {
    param([string]$Path)
    $identity = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
    & icacls.exe $Path /inheritance:r /grant:r ($identity + ':(F)') 'SYSTEM:(F)' | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "Could not restrict access to $Path." }
}

try {
    $configText = $env:RCLONE_CONFIG
    $configPassword = $env:RCLONE_CONFIG_PASS
    $requestedRemote = $env:RCLONE_REMOTE
    Remove-Item Env:RCLONE_CONFIG -ErrorAction SilentlyContinue

    if ([string]::IsNullOrWhiteSpace($configText)) {
        throw 'RCLONE_CONFIG is empty. Add it as a repository Actions secret.'
    }

    $identity = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
    if ($identity.Substring($identity.LastIndexOf('\') + 1) -ne 'runneradmin') {
        throw "Expected runneradmin context, but bootstrap runs as '$identity'."
    }

    $configDirectory = Join-Path $env:APPDATA 'rclone'
    New-Item -ItemType Directory -Path $configDirectory -Force | Out-Null
    $configPath = Join-Path $configDirectory 'rclone.conf'
    [System.IO.File]::WriteAllText($configPath, $configText, (New-Object System.Text.UTF8Encoding($false)))
    $configText = $null
    Protect-File -Path $configPath
    Write-Log "Wrote rclone configuration for $identity."

    $passwordPath = Join-Path $Root 'rclone-config-pass.txt'
    if (-not [string]::IsNullOrEmpty($configPassword)) {
        [System.IO.File]::WriteAllText($passwordPath, $configPassword, (New-Object System.Text.UTF8Encoding($false)))
        Protect-File -Path $passwordPath
        $env:RCLONE_CONFIG_PASS = $configPassword
    } else {
        Remove-Item -LiteralPath $passwordPath -Force -ErrorAction SilentlyContinue
    }
    $configPassword = $null

    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

    # WinFsp is required by rclone mount on Windows.
    $winFspVersion = '2.2.26323'
    $winFspMsi = Join-Path $Root ('winfsp-' + $winFspVersion + '.msi')
    $winFspUrl = 'https://github.com/winfsp/winfsp/releases/download/v2.2/winfsp-2.2.26323.msi'
    $winFspSha256 = '36CE01F9EEDBBE6842B7FB4BEDC79D7D4F71983E8ACEB6877B46A07B331C7E19'
    if (-not (Test-Path -LiteralPath $winFspMsi)) {
        Write-Log "Downloading WinFsp $winFspVersion."
        Invoke-WebRequest -Uri $winFspUrl -OutFile $winFspMsi -UseBasicParsing
    }
    $actualWinFspHash = (Get-FileHash -LiteralPath $winFspMsi -Algorithm SHA256).Hash
    if ($actualWinFspHash -ne $winFspSha256) { throw "WinFsp installer SHA-256 mismatch: $actualWinFspHash" }

    Write-Log 'Installing WinFsp silently.'
    $msiArguments = '/i "' + $winFspMsi + '" /qn /norestart'
    $msi = Start-Process -FilePath (Join-Path $env:SystemRoot 'System32\msiexec.exe') -ArgumentList $msiArguments -Wait -PassThru -WindowStyle Hidden
    if ($msi.ExitCode -notin @(0, 3010)) { throw "WinFsp installation failed with exit code $($msi.ExitCode)." }
    if ($msi.ExitCode -eq 3010) { Write-Log 'WinFsp requested a reboot (3010); attempting the mount without rebooting.' }
    else { Write-Log 'WinFsp installation completed.' }

    # rclone is a portable executable; no package manager or Node runtime is needed.
    $rcloneVersion = '1.76.0'
    $rcloneZip = Join-Path $Root ('rclone-v' + $rcloneVersion + '-windows-amd64.zip')
    $rcloneUrl = 'https://github.com/rclone/rclone/releases/download/v1.76.0/rclone-v1.76.0-windows-amd64.zip'
    $rcloneSha256 = '8B4FD2737ADE4E70C057EF4A49DEB7CFFE94B0FB9D7587C189D149823F21A1DC'
    if (-not (Test-Path -LiteralPath $rcloneZip)) {
        Write-Log "Downloading rclone $rcloneVersion."
        Invoke-WebRequest -Uri $rcloneUrl -OutFile $rcloneZip -UseBasicParsing
    }
    $actualRcloneHash = (Get-FileHash -LiteralPath $rcloneZip -Algorithm SHA256).Hash
    if ($actualRcloneHash -ne $rcloneSha256) { throw "rclone archive SHA-256 mismatch: $actualRcloneHash" }

    $extractDirectory = Join-Path $Root 'rclone-extract'
    if (Test-Path -LiteralPath $extractDirectory) { Remove-Item -LiteralPath $extractDirectory -Recurse -Force }
    Expand-Archive -LiteralPath $rcloneZip -DestinationPath $extractDirectory -Force
    $rcloneSource = Get-ChildItem -LiteralPath $extractDirectory -Filter 'rclone.exe' -Recurse | Select-Object -First 1
    if (-not $rcloneSource) { throw 'rclone.exe was not found in the downloaded archive.' }
    $rcloneExe = Join-Path $Root 'rclone.exe'
    Copy-Item -LiteralPath $rcloneSource.FullName -Destination $rcloneExe -Force
    Write-Log "Installed rclone $rcloneVersion at $rcloneExe."

    if (Test-Path -LiteralPath $passwordPath) { $env:RCLONE_CONFIG_PASS = [System.IO.File]::ReadAllText($passwordPath) }
    $remoteOutput = @(& $rcloneExe listremotes --config $configPath 2>&1)
    if ($LASTEXITCODE -ne 0) { throw "rclone could not read the config. Output: $($remoteOutput -join ' ')" }
    $remoteNames = @($remoteOutput | ForEach-Object { "$_".Trim() } | Where-Object { $_ -match '^[^:]+:$' })
    if ($remoteNames.Count -eq 0) { throw 'The rclone config contains no usable remotes.' }

    $remoteSpec = $null
    if (-not [string]::IsNullOrWhiteSpace($requestedRemote)) {
        $remoteSpec = $requestedRemote.Trim()
        if ($remoteSpec -notmatch ':') { $remoteSpec += ':' }
        $remoteName = ($remoteSpec -split ':', 2)[0] + ':'
        if ($remoteNames -notcontains $remoteName) {
            throw "RCLONE_REMOTE '$remoteSpec' does not match a configured remote. Available: $($remoteNames -join ', ')"
        }
    } elseif ($remoteNames.Count -eq 1) {
        $remoteSpec = $remoteNames[0]
    } else {
        throw "More than one rclone remote is configured. Set repository variable RCLONE_REMOTE to the desired remote, for example '$($remoteNames[0])'. Available: $($remoteNames -join ', ')"
    }

    $remotePath = Join-Path $Root 'rclone-remote.txt'
    [System.IO.File]::WriteAllText($remotePath, $remoteSpec, (New-Object System.Text.UTF8Encoding($false)))
    Protect-File -Path $remotePath

    $mountScriptSource = Join-Path $PSScriptRoot 'rclone-mount-x.ps1'
    if (-not (Test-Path -LiteralPath $mountScriptSource)) { throw "Mount helper not found: $mountScriptSource" }
    $mountScript = Join-Path $Root 'rclone-mount-x.ps1'
    Copy-Item -LiteralPath $mountScriptSource -Destination $mountScript -Force

    $taskName = 'Rclone X Drive'
    $powershellExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $taskArguments = '-NoLogo -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "' + $mountScript + '"'
    $action = New-ScheduledTaskAction -Execute $powershellExe -Argument $taskArguments
    $trigger = New-ScheduledTaskTrigger -AtLogOn -User $identity
    $triggers = @($trigger)
    # Also remount when an RDP session reconnects (StateChange 3 = RemoteConnect),
    # in case the mount process died while the session was disconnected. The mount
    # script is idempotent and exits quietly if X: is already mounted.
    try {
        $stateClass = Get-CimClass -Namespace 'Root/Microsoft/Windows/TaskScheduler' -ClassName 'MSFT_TaskSessionStateChangeTrigger' -ErrorAction Stop
        $reconnectTrigger = New-CimInstance -CimClass $stateClass -ClientOnly -Property @{ StateChange = 3; UserId = $identity; Enabled = $true }
        $triggers += $reconnectTrigger
    } catch {
        Write-Log "Reconnect trigger unavailable; using logon trigger only. $($_.Exception.Message)"
    }
    $principal = New-ScheduledTaskPrincipal -UserId $identity -LogonType Interactive -RunLevel Highest
    $settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1) -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew
    Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $triggers -Principal $principal -Settings $settings -Force | Out-Null

    Write-Log "Registered '$taskName' to mount $remoteSpec as X: when runneradmin logs on."
    try {
        Start-ScheduledTask -TaskName $taskName -ErrorAction Stop
        Write-Log 'Requested immediate start; if no interactive token exists, the AtLogOn trigger will start it at the next RDP logon.'
    } catch {
        Write-Log "Immediate start unavailable; the task will run at the next RDP logon. $($_.Exception.Message)"
    }

    Remove-Item Env:RCLONE_CONFIG_PASS -ErrorAction SilentlyContinue
    Write-Log 'Rclone background setup completed.'
} catch {
    Write-Log "ERROR: $($_.Exception.Message)"
    exit 1
}

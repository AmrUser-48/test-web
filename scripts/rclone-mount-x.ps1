# Runs in runneradmin's interactive desktop session at logon / RDP reconnect.
# Idempotent: exits quietly if X: is already an rclone mount.
$ErrorActionPreference = 'Stop'
$Root = Join-Path $env:ProgramData 'Rclone'
$LogPath = Join-Path $Root 'rclone-mount.log'
# rclone keeps its own log open for writing, so it must NOT share a file with
# Write-Log below (AppendAllText would hit a sharing violation).
$RcloneLogPath = Join-Path $Root 'rclone-mount-rclone.log'
$rcloneExe = Join-Path $Root 'rclone.exe'
$configPath = Join-Path $env:APPDATA 'rclone\rclone.conf'
$remotePath = Join-Path $Root 'rclone-remote.txt'
$passwordPath = Join-Path $Root 'rclone-config-pass.txt'
$driveRoot = 'X:\'
$MaxAttempts = 3

function Write-Log {
    param([string]$Message)
    $line = '[{0}] {1}{2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message, [Environment]::NewLine
    try {
        [System.IO.File]::AppendAllText($LogPath, $line, (New-Object System.Text.UTF8Encoding($false)))
    } catch {
        # Never let logging take down the mount.
    }
}

try {
    if (-not (Test-Path -LiteralPath $rcloneExe)) { throw "rclone executable not found: $rcloneExe" }
    if (-not (Test-Path -LiteralPath $configPath)) { throw "rclone config not found: $configPath" }
    if (-not (Test-Path -LiteralPath $remotePath)) { throw "Remote selection file not found: $remotePath" }

    $remoteSpec = [System.IO.File]::ReadAllText($remotePath).Trim()
    if ([string]::IsNullOrWhiteSpace($remoteSpec)) { throw 'Selected rclone remote is empty.' }

    if (Test-Path -LiteralPath $passwordPath) { $env:RCLONE_CONFIG_PASS = [System.IO.File]::ReadAllText($passwordPath) }

    $existing = Get-CimInstance Win32_LogicalDisk -Filter "DeviceID='X:'" -ErrorAction SilentlyContinue
    if ($existing) {
        $existingMount = Get-CimInstance Win32_Process -Filter "Name='rclone.exe'" -ErrorAction SilentlyContinue |
            Where-Object { $_.CommandLine -match '(?i)\bmount\b' -and $_.CommandLine -match '(?i)\bX:' }
        if ($existingMount) {
            Write-Log 'X: already has an rclone mount; leaving it untouched.'
            exit 0
        }
        throw 'Drive letter X: is already occupied by another device or mapping. No drive was replaced.'
    }

    $cachePath = Join-Path $env:LOCALAPPDATA 'rclone\cache'
    New-Item -ItemType Directory -Path $cachePath -Force | Out-Null

    $arguments = @(
        'mount',
        $remoteSpec,
        'X:',
        '--config', $configPath,
        '--network-mode',
        '--vfs-cache-mode', 'full',
        '--vfs-cache-max-size', '5G',
        '--vfs-cache-max-age', '24h',
        '--dir-cache-time', '12h',
        '--drive-acknowledge-abuse',
        '--cache-dir', $cachePath,
        '--log-file', $RcloneLogPath,
        '--log-level', 'INFO',
        '--volname', 'Rclone'
    )
    $quotedArguments = foreach ($argument in $arguments) {
        $value = [string]$argument
        if ($value -match '[\s"]') { '"' + $value.Replace('"', '\"') + '"' }
        else { $value }
    }
    $argumentLine = $quotedArguments -join ' '

    $mounted = $false
    $lastError = $null
    for ($attempt = 1; $attempt -le $MaxAttempts -and -not $mounted; $attempt++) {
        $rclone = Start-Process -FilePath $rcloneExe -ArgumentList $argumentLine -WindowStyle Hidden -PassThru
        Write-Log "Attempt ${attempt}/${MaxAttempts}: started rclone mount for $remoteSpec as X: (PID $($rclone.Id))."

        for ($i = 0; $i -lt 90; $i++) {
            Start-Sleep -Seconds 1
            $rclone.Refresh()
            if ($rclone.HasExited) {
                $lastError = "rclone mount exited early with code $($rclone.ExitCode). Check $RcloneLogPath."
                break
            }
            if (Test-Path -LiteralPath $driveRoot) {
                $mounted = $true
                break
            }
        }

        if (-not $mounted) {
            if (-not $rclone.HasExited) {
                $lastError = "X: did not become accessible within 90 seconds. Check $RcloneLogPath."
                Stop-Process -Id $rclone.Id -Force -ErrorAction SilentlyContinue
            }
            Write-Log "Attempt $attempt failed: $lastError"
            if ($attempt -lt $MaxAttempts) { Start-Sleep -Seconds 10 }
        }
    }
    if (-not $mounted) { throw $lastError }

    Write-Log "Mounted $remoteSpec as X: in the interactive desktop session."
} catch {
    Write-Log "ERROR: $($_.Exception.Message)"
    exit 1
}

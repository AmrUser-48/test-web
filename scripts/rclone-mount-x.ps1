# Runs in runneradmin's interactive desktop session at logon.
$ErrorActionPreference = 'Stop'
$Root = Join-Path $env:ProgramData 'Rclone'
$LogPath = Join-Path $Root 'rclone-mount.log'
$rcloneExe = Join-Path $Root 'rclone.exe'
$configPath = Join-Path $env:APPDATA 'rclone\rclone.conf'
$remotePath = Join-Path $Root 'rclone-remote.txt'
$passwordPath = Join-Path $Root 'rclone-config-pass.txt'
$driveRoot = 'X:\'

function Write-Log {
    param([string]$Message)
    $line = '[{0}] {1}{2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message, [Environment]::NewLine
    [System.IO.File]::AppendAllText($LogPath, $line, (New-Object System.Text.UTF8Encoding($false)))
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
        '--vfs-cache-mode', 'writes',
        '--cache-dir', $cachePath,
        '--log-file', $LogPath,
        '--log-level', 'INFO',
        '--volname', 'Rclone'
    )
    $quotedArguments = foreach ($argument in $arguments) {
        $value = [string]$argument
        if ($value -match '[\s"]') { '"' + $value.Replace('"', '\"') + '"' }
        else { $value }
    }

    $rclone = Start-Process -FilePath $rcloneExe -ArgumentList ($quotedArguments -join ' ') -WindowStyle Hidden -PassThru
    Write-Log "Started rclone mount for $remoteSpec as X: (PID $($rclone.Id))."

    $mounted = $false
    for ($i = 0; $i -lt 90; $i++) {
        Start-Sleep -Seconds 1
        $rclone.Refresh()
        if ($rclone.HasExited) { throw "rclone mount exited early with code $($rclone.ExitCode). Check $LogPath." }
        if (Test-Path -LiteralPath $driveRoot) {
            $mounted = $true
            break
        }
    }
    if (-not $mounted) { throw "X: did not become accessible within 90 seconds. Check $LogPath." }

    Write-Log "Mounted $remoteSpec as X: in the interactive desktop session."
} catch {
    Write-Log "ERROR: $($_.Exception.Message)"
    exit 1
}

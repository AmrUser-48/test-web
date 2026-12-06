# Hides (never kills) the Hosted Compute Agent console window in runneradmin's
# RDP session. Started by the "Hide Hosted Compute Agent Window" logon task.
#
# The agent window is not there yet at the instant of logon and it is often owned
# by a terminal/console host rather than by the agent process itself, so this
# script (1) polls for up to 90 seconds, (2) hides windows owned by the agent AND
# by its console-host / terminal parents, and (3) keeps watching a few seconds
# after the last hide in case a second window (ConPTY + Windows Terminal) appears.
#
# Safety: only terminal/console hosts that are ancestors of the agent are
# treated as owners. explorer.exe and other system processes are never touched.

$ErrorActionPreference = 'SilentlyContinue'
$LogPath = Join-Path $env:ProgramData 'hosted-compute-agent-window.log'
$MaxWaitSeconds = 90
$QuietSecondsAfterHide = 8

function Write-Log {
    param([string]$Message)
    $line = '[{0}] {1}{2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message, [Environment]::NewLine
    try { [System.IO.File]::AppendAllText($LogPath, $line, (New-Object System.Text.UTF8Encoding($false))) } catch { }
}

Add-Type -TypeDefinition @'
using System;
using System.Text;
using System.Collections.Generic;
using System.Runtime.InteropServices;

public static class HcaWindowHider
{
    private delegate bool EnumWindowsProc(IntPtr hWnd, IntPtr lParam);

    [DllImport("user32.dll")]
    private static extern bool EnumWindows(EnumWindowsProc callback, IntPtr lParam);

    [DllImport("user32.dll")]
    private static extern bool IsWindowVisible(IntPtr hWnd);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern int GetWindowText(IntPtr hWnd, StringBuilder text, int maxCount);

    [DllImport("user32.dll")]
    private static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint processId);

    [DllImport("user32.dll")]
    private static extern bool ShowWindowAsync(IntPtr hWnd, int command);

    public static int Hide(uint[] ownerPids, uint selfPid)
    {
        var owners = new HashSet<uint>(ownerPids);
        int hidden = 0;
        EnumWindows(delegate(IntPtr hWnd, IntPtr lParam)
        {
            if (!IsWindowVisible(hWnd))
                return true;

            uint processId;
            GetWindowThreadProcessId(hWnd, out processId);
            if (processId == selfPid)
                return true;

            var title = new StringBuilder(512);
            GetWindowText(hWnd, title, title.Capacity);
            string caption = title.ToString();

            bool match =
                owners.Contains(processId) ||
                caption.IndexOf("hosted-compute-agent", StringComparison.OrdinalIgnoreCase) >= 0 ||
                caption.IndexOf("hosted compute agent", StringComparison.OrdinalIgnoreCase) >= 0;

            if (match && ShowWindowAsync(hWnd, 0))
                hidden++;
            return true;
        }, IntPtr.Zero);
        return hidden;
    }
}
'@

# Process IDs whose windows should be hidden: the agent, its console host
# children, and any terminal/shell ancestors (never explorer or system processes).
function Get-AgentWindowOwners {
    $all = @(Get-CimInstance -ClassName Win32_Process)
    $byId = @{}
    foreach ($p in $all) { $byId[[uint32]$p.ProcessId] = $p }

    $consoleHosts = @('conhost.exe', 'openconsole.exe')
    $terminalAncestors = @('windowsterminal.exe', 'wt.exe', 'conhost.exe', 'openconsole.exe', 'cmd.exe', 'powershell.exe', 'pwsh.exe')
    $owners = New-Object 'System.Collections.Generic.HashSet[uint32]'

    foreach ($agent in @($all | Where-Object { $_.Name -like '*hosted-compute-agent*' })) {
        [void]$owners.Add([uint32]$agent.ProcessId)

        foreach ($child in $all) {
            if ([uint32]$child.ParentProcessId -eq [uint32]$agent.ProcessId -and $consoleHosts -contains $child.Name.ToLowerInvariant()) {
                [void]$owners.Add([uint32]$child.ProcessId)
            }
        }

        $current = $byId[[uint32]$agent.ParentProcessId]
        $depth = 0
        while ($current -and $depth -lt 6 -and $terminalAncestors -contains $current.Name.ToLowerInvariant()) {
            [void]$owners.Add([uint32]$current.ProcessId)
            $current = $byId[[uint32]$current.ParentProcessId]
            $depth++
        }
    }
    $owners
}

Write-Log "Watching for the Hosted Compute Agent window (up to $MaxWaitSeconds s)."
$deadline = (Get-Date).AddSeconds($MaxWaitSeconds)
$lastHide = $null
$totalHidden = 0
while ((Get-Date) -lt $deadline) {
    $owners = @(Get-AgentWindowOwners)
    $hidden = [HcaWindowHider]::Hide([uint32[]]$owners, [uint32]$PID)
    if ($hidden -gt 0) {
        $totalHidden += $hidden
        $lastHide = Get-Date
        Write-Log "Hid $hidden window(s); owner PIDs: $($owners -join ', ')"
    }
    if ($lastHide -and ((Get-Date) - $lastHide).TotalSeconds -ge $QuietSecondsAfterHide) { break }
    Start-Sleep -Seconds 1
}

if ($totalHidden -eq 0) {
    $agentSeen = @(Get-CimInstance -ClassName Win32_Process | Where-Object { $_.Name -like '*hosted-compute-agent*' }).Count
    Write-Log "No window hidden. Agent processes seen: $agentSeen."
} else {
    Write-Log "Done; hid $totalHidden window(s) in total. The agent process was not stopped."
}

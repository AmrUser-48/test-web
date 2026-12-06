# One-time setup (run from an ELEVATED PowerShell on the PC that runs win_11.launcher.ps1).
#
# By default Windows will not hand a saved password to an RDP server that only
# offers NTLM / a self-signed certificate (the GitHub runner), so mstsc ignores
# the credential the launcher saves and asks for the password every time.
# This adds ONLY the runner's Tailscale name to the per-machine allow list
# "Allow delegating saved credentials with NTLM-only server authentication".
# Nothing else is changed; remove it with -Remove.
#
#   .\scripts\enable-rdp-saved-credentials.ps1
#   .\scripts\enable-rdp-saved-credentials.ps1 -Remove

#Requires -RunAsAdministrator
param(
    [string[]]$Targets = @('win-runner'),
    [switch]$Remove
)

$ErrorActionPreference = 'Stop'
$Root = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\CredentialsDelegation'
$List = Join-Path $Root 'AllowSavedCredentialsWhenNTLMOnly'

foreach ($Path in @($Root, $List)) {
    if (-not (Test-Path -LiteralPath $Path)) { New-Item -Path $Path | Out-Null }
}

$Item = Get-Item -LiteralPath $List
$Existing = @{}
foreach ($Name in $Item.GetValueNames()) { $Existing[$Name] = [string]$Item.GetValue($Name) }

if ($Remove) {
    foreach ($Target in $Targets) {
        $Entry = "TERMSRV/$Target"
        foreach ($Name in @($Existing.Keys)) {
            if ($Existing[$Name] -eq $Entry) {
                Remove-ItemProperty -LiteralPath $List -Name $Name
                Write-Host "Removed $Entry"
            }
        }
    }
    return
}

Set-ItemProperty -LiteralPath $Root -Name 'AllowSavedCredentialsWhenNTLMOnly' -Type DWord -Value 1
Set-ItemProperty -LiteralPath $Root -Name 'ConcatenateDefaults_AllowSavedNTLMOnly' -Type DWord -Value 1

foreach ($Target in $Targets) {
    $Entry = "TERMSRV/$Target"
    if ($Existing.Values -contains $Entry) {
        Write-Host "$Entry is already allowed."
        continue
    }
    $Index = 1
    while ($Existing.ContainsKey([string]$Index)) { $Index++ }
    New-ItemProperty -LiteralPath $List -Name ([string]$Index) -PropertyType String -Value $Entry | Out-Null
    $Existing[[string]$Index] = $Entry
    Write-Host "Allowed saved credentials for $Entry"
}

Write-Host 'Done. Close any open Remote Desktop windows and run win_11.launcher.ps1 again.'

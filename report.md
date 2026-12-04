**Copy:** public-safe version for this repository. Public IPs, tailnet suffix, and machine names are redacted; the full version stays on the runner Desktop.

# Runner report: RDP / YouTube playback glitching (Tailscale relay fallback)

**Date:** 2026-12-04 (local timezone UTC+2)
**Audience:** ChatGPT / whoever edits the GitHub Actions workflow, the local runner launcher script, and the local PC configuration.

---

## 1. TL;DR (read this first)

The runner VM itself is healthy. The problem is the **network path between the user's PC and the runner**:

1. Tailscale is **not using a direct connection**. All traffic goes through Tailscale's **DERP relay in Warsaw (`waw`)**.
   - Measured RTT: **167–171 ms**, no packet loss, very stable.
   - Direct connection existed earlier today and then broke.
2. The user's home router uses **symmetric NAT** (it assigns a different external UDP port for every destination). Tailscale can only connect directly by *guessing* a port, so it succeeds sometimes and fails most of the time.
3. The runner VM has **no public IP** (only Azure outbound SNAT), so the PC cannot reliably dial the VM; only the VM can try to dial the PC, and the PC's symmetric NAT rejects that. This makes the "lottery" worse.
4. When relayed, RDP switched itself into **"optimize for the minimum use of network bandwidth"** mode (Windows event `RdpCoreTS` ID 166). That drops frame rate/quality — this is what the user sees as glitching.

**Latency itself is NOT the cause of the glitch.** Bandwidth/throughput and the relay fallback are.

### Desired end state
- Tailscale path is **direct** (`CurAddr` non-empty, `tailscale ping` shows `via <public-ip>:port`, not `via DERP(...)`).
- RDP stays in high-quality mode.
- Ideally the runner VM lives in an **EU Azure region** instead of `WestUS3` (Phoenix, USA), because the user is in **Ukraine**.

### Password prompt (separate issue)
- Current fix: **section G** (per-run credential write; display settings untouched).
- Preferred long-term fix: **section H** (stable Tailscale hostname, save the password once, no `$RdpPassword` in the launcher).

---

## 2. Environment facts

### Runner VM
| Item | Value |
|---|---|
| Cloud | Microsoft Azure |
| Region | `WestUS3` (Phoenix, Arizona, USA) |
| VM name (IMDS) | `<vm-name>` |
| VM size | `Standard_D4ads_v6` |
| vCPU / RAM | 4 vCPU (2 physical cores) / 16 GB |
| OS | Windows Server 2022 Datacenter, build 20348 |
| GPU | **None** — `Microsoft Hyper-V Video` + `Microsoft Remote Display Adapter` |
| Private IP | `10.x.x.x/20` (gateway `10.x.x.1`) |
| Public IP | **None** — IMDS returns `publicIpAddress: ""`; only Azure outbound SNAT (`<azure-snat-ip>:58369` via STUN) |
| GitHub runner name | `<runner-name>` |
| Previous runner (offline) | `<old-runner-name>` (last seen ~20 min before this report) |

### Tailscale
| Item | Value |
|---|---|
| Version | `1.104.4` (commit `9382131983ca…`) |
| Tailnet | `<tailnet>.ts.net` |
| This node | `<runner-name>` = `100.x.y.z`, home DERP `lax` (`lax` 8 ms) |
| User PC | `<pc-name>` = `100.x.y.z`, OS Windows, home DERP `waw` |
| Peer state | `Online: true`, **`CurAddr: ""`** (no direct path), `Relay: "waw"` |
| Distance | DERP `waw` is ~155 ms from the runner; nearest DERP `lax` is 8 ms |
| Bytes with peer | Rx ≈ 12.5 MB, Tx ≈ 181 MB (server → client dominates) |

### RDP
| Item | Value |
|---|---|
| Session | `rdp-tcp#0`, session id 2, user `runneradmin` |
| Client resolution | `1024 x 768`, 32-bit |
| Transport | RDP multi-transport negotiated **UDP** (tunnel 1), but that UDP is carried inside the Tailscale DERP/TCP relay |
| Graphics | `RemoteFX guest mode`; protocol `0x80105`; **`AVC available: 0`** (no H.264/AVC444 encoder, because no GPU) |
| Adaptive graphics | At **10:53:44** event `166`: *"changed to optimize for the minimum use of network bandwidth"* |
| Observed throughput | ≈ **2.5 Mbps** server → client during video (22.35 MB in 71 s), ≈ 0.2 Mbps idle |
| TCP retransmits | ~0 during sampling — the link is not lossy, just narrow/latency-heavy |

---

## 3. Symptom

- Watching YouTube in the RDP session stutters / glitches.
- Watching is sometimes perfectly smooth in Full HD.
- User states CPU is not loaded and GPU is not the issue; local thin client is near 0% CPU.
- Everything is fine for normal desktop work; only continuous video suffers.

---

## 4. Evidence / timeline (Tailscale log on the VM, times UTC)

```
06:32:33  peer endpoints advertised: <peer-public-ip>:9653 (STUN) + 192.168.0.3:41641 (LAN)
06:32:39  DIRECT path established: <peer-public-ip>:33902, "new contact ... via=direct"
06:32–08:30  direct connection working  ← this is when Full HD was smooth
08:30:51  peer disco key changed + peer public IP changed to <peer-public-ip>:29144
08:43:13  hole-punch attempt: <peer-public-ip>:19313 + :41641 → endpoint deleted, punch failed
now       CurAddr=""  Relay=waw  RTT 168 ms  → all traffic via DERP
```

### Proof of symmetric NAT on the user's router

Same local UDP socket, different external ports per destination:

| Time | External endpoint(s) seen |
|---|---|
| 06:32 | `<peer-public-ip>:9653` (STUN) **and** `<peer-public-ip>:33902` (punch) |
| 08:30 | `<peer-public-ip>:29144` |
| 08:43 | `<peer-public-ip>:19313` **and** `<peer-public-ip>:41641` |

A cone NAT keeps **one** external port. Changing the port per destination = **symmetric NAT**.
Tailscale can only beat symmetric NAT by port prediction (birthday-paradox punching), which is why the direct path is intermittent.

### Why the VM having no public IP makes it worse

- The VM's only "public" address is an Azure SNAT mapping (`<azure-snat-ip>:58369`) that is created by outbound traffic and is shared/pooled.
- Inbound UDP to that address from the PC is not reliably delivered unless it matches an existing flow.
- So the VM tries to dial the PC's STUN-discovered port, but the PC's symmetric NAT will not accept packets from the VM's address/port pair.
- Result: direct only works when Tailscale's port-guessing gets lucky (which it did at 06:32 and not after 08:30).

---

## 5. Root cause

1. **Primary:** Peer (user PC) is behind **symmetric NAT**; Tailscale cannot reliably hole-punch, so it falls back to DERP relay `waw`.
2. **Aggravating:** Runner VM has **no public IP**, so there is no stable endpoint the PC can dial to force a direct path.
3. **Amplifier:** On the relay, RDP's RemoteFX adaptive graphics drops to **minimum-bandwidth mode**, reducing frame rate/quality — perceived as "glitching".
4. **Secondary (quality ceiling, not the trigger):** No GPU on the VM → `AVC available: 0`, so RDP cannot use H.264/AVC444 and relies on RemoteFX progressive, which is less efficient for video. Also Chrome decodes YouTube in software.

**Latency (168 ms) is not the root cause.** Bandwidth/throughput and the relay fallback are.

---

## 6. Recommended changes (priority order)

### A. Move the runner VM to an EU region  ⭐ biggest win
User is in **Ukraine**. `WestUS3` (Phoenix) is ~9,000 km away → ~150–170 ms unavoidable RTT and every packet crosses the Atlantic twice.
Choose the closest Azure region available to the subscription, e.g.:
`polandcentral`, `swedencentral`, `germanywestcentral`, `westeurope`, `northeurope`.

**Ask:** make the VM region a parameter in the workflow/launcher, defaulting to the closest EU region. Even on DERP, this reduces RTT from ~168 ms to ~20–40 ms and gives the relay far more headroom.

### B. Give the runner VM a public IP + allow inbound UDP 41641  ⭐ makes direct reliable
This is the most robust fix and requires **no changes on the user's router**.

With a public IP, Tailscale on the VM advertises a stable `<public-ip>:41641`. The PC can always dial that (outbound from the PC is allowed even through symmetric NAT, and replies are permitted). Direct path becomes reliable.

Azure CLI sketch (adapt names/RG):
```bash
# 1. Static public IP
az network public-ip create \
  --resource-group <RG> --name <RUNNER>-pip \
  --sku Standard --allocation-method Static

# 2. Attach to the VM NIC
az network nic ip-config update \
  --resource-group <RG> --nic-name <NIC> --name ipconfig1 \
  --public-ip-address <RUNNER>-pip

# 3. Allow Tailscale direct (UDP 41641) inbound
az network nsg rule create \
  --resource-group <RG> --nsg-name <NSG> \
  --name Allow-Tailscale-UDP --priority 1000 \
  --direction Inbound --access Allow --protocol Udp \
  --destination-port-ranges 41641
```
If the VM is created with `az vm create`, the equivalent flags are `--public-ip-sku Standard` plus an NSG rule, or create the VM with `--public-ip-address <RUNNER>-pip`.

Verify after boot:
```powershell
tailscale status --json   # Self.Addrs should include <public-ip>:41641
tailscale ping <pc>
```
A direct path should appear within a few seconds and stay.

### C. Fix the user's home network (optional if B is done)
1. **Enable UPnP / NAT-PMP** in the router (see glossary). This lets Tailscale open a stable UDP mapping automatically.
2. Or **port-forward UDP 41641** to the PC's LAN IP, with a DHCP reservation so the LAN IP is stable. A dynamic WAN IP is fine — port forwarding is on the LAN side.
3. Avoid **double NAT** (ISP ONT + own router): bridge one of them.
4. Use **wired Ethernet** instead of Wi-Fi if possible (many Wi-Fi/mobile routers behave as symmetric NAT).
5. No VPN/proxy on the PC (user confirms none is in use).

### D. RDP password prompt (display settings untouched)

Nothing about resolution, colour depth, graphics or bandwidth is changed. Only these `.rdp` lines:

```ini
prompt for credentials:i:0
promptcredentialonce:i:0      ; was 1
authentication level:i:0      ; was 2
enablecredsspsupport:i:1
```

Why the prompt happened:
- `authentication level:i:2` shows the "identity can't be verified" warning on every connection, because each ephemeral runner has a new self-signed RDP certificate. That warning can stop mstsc from reusing the saved credential, so it asks for the password.
- `promptcredentialonce:i:1` forces a credential prompt.

The password is stored in Windows Credential Manager on the PC as `TERMSRV/<runner-tailscale-ip>` (user `.\runneradmin`). mstsc looks up a **Domain** credential, so the launcher now writes that with `cmdkey /add:`, falling back to Generic, then the existing `CredWrite` helper.

**Changing IP is expected, not a problem:** the workflow uses `hostname: <runner-name>-${{ github.run_id }}`, so each run gets a new Tailscale name **and** a new IP. A credential saved for an old IP is never reused. The launcher therefore writes `TERMSRV/<current-ip>` on every launch, right before `mstsc`. That is why no typing is needed even though the IP changes. The old entry is simply unused (harmless leftover in Credential Manager).

If it still prompts:
```powershell
cmdkey /list:TERMSRV/<current-ip>   # must be the IP of THIS run, not an old one
control keymgr.dll
```
- Entry present for the **current** IP -> a client policy is blocking saved credentials (`DisablePasswordSaving=1` under `...\Policies\Microsoft\Windows NT\Terminal Services`).
- Entry missing -> the save failed, or the script ran as a different Windows user than mstsc (e.g. elevated with another admin account).

**Optional "save once forever":** give the runner a fixed Tailscale hostname (e.g. `hostname: win-runner` in the workflow) and connect by that DNS name instead of the IP. Then the target `TERMSRV/win-runner` stays constant, so one saved credential works across runs. Caveat: only if one runner runs at a time, otherwise Tailscale renames the second node.

### E. Launcher pre-flight checks (local script)
Add these checks to the launcher so failures are visible instead of silent:

```powershell
# 1. Is the local router able to open a UDP hole?
$nc = tailscale netcheck 2>&1 | Out-String
if ($nc -match 'portmap:\s*$' -or $nc -match 'portmap:\s*no') {
    Write-Warning "No UPnP/NAT-PMP. Direct connections will be unreliable (will fall back to DERP relay)."
}
if ($nc -match 'MappingVariesByDestIP:\s*true') {
    Write-Warning "Symmetric NAT detected on the local network."
}
if ($nc -match 'udp:\s*false') {
    Write-Warning "Outbound UDP is blocked (firewall/AV/VPN). Tailscale cannot go direct."
}

# 2. After the runner VM is up: require a direct path
$r = tailscale ping --until-direct --c 10 <runner-hostname> 2>&1 | Out-String
if ($r -match 'via DERP') {
    Write-Warning "Relayed via DERP - RDP video will stutter. Check public IP / NSG / UPnP."
} else {
    Write-Host "Direct Tailscale path OK"
}
```

Also check `tailscale status --json`: for the runner peer, `CurAddr` must be non-empty and `Relay` should be irrelevant.

### F. GitHub Actions workflow tweaks
- Parameterize `azure_location` with a default of the closest EU region (see A).
- Attach a public IP and the UDP 41641 NSG rule (see B).
- Install Tailscale and bring it up **before** registering the runner, with a **stable hostname** so logs/ACLs/diagnostics are consistent across ephemeral runs:
  ```powershell
  tailscale up --authkey $env:TS_AUTHKEY --hostname <stable-name> --unattended --accept-dns=false
  ```
- Ensure the Windows firewall allows `tailscaled.exe` inbound on Private and Public profiles (Tailscale usually creates rules; verify).
- If the image is Server Core, switch to **Windows Server 2022 Datacenter with Desktop Experience** — Chrome/RDP video need the desktop stack.
- Consider logging `tailscale netcheck` and `tailscale status --json` into the job output for future diagnostics.

### G. Launcher credential fix (password prompt only)

Changed only credential handling. Resolution, colour depth, graphics and bandwidth settings are untouched.

- `.rdp`: `promptcredentialonce:i:0`, `authentication level:i:0` (were `1` / `2`). Prevents the per-run certificate warning that discarded the saved credential.
- Save the credential as the type mstsc actually reads: `cmdkey /add:"TERMSRV/<ip>" /user:".\runneradmin"` (Domain), then `/generic:` fallback, then the existing `CredWrite` helper.
- Verify with `cmdkey /list:"TERMSRV/<ip>"`; warn if missing.
- Warn about `DisablePasswordSaving` and Credential Delegation policy.
- No credential is printed, logged or sent anywhere. The script uses the local `$RdpPassword` value the user fills in; nothing was requested or read by this diagnosis.

**Security:** never put `$GitHubToken` / `$RdpPassword` into the copy of the script that lives on the runner VM, and never paste them into chat or logs. Keep the real values only in the local copy on the user's PC. The earlier "credential write verified" note refers to a dummy value (`TestPass123`) written to a throwaway target (`TERMSRV/rdptest`) and deleted — not a real credential.

If it still prompts and `TERMSRV/<ip>` exists, a client policy is rejecting saved credentials. If the entry is missing, the script and mstsc are running as different Windows users.

### H. Variant: stable hostname — save the password once, keep `$RdpPassword` out of the launcher

This is the "connect once, remember forever" design. It removes the per-run credential write and does not need the RDP password in the script at all.

**Status:** implemented in `AmrUser-48/test-web` on branch **`winrun`** (commits `d613e49` + `05c60a6`), together with the taskbar settings in section I. The branch is meant to stay unmerged; the launcher targets it directly.

**Why it works:** mstsc keys saved credentials by the address in `full address`. Today that address is the Tailscale IP, which changes every run, so a new credential must be written each time. If the runner always has the same Tailscale name and mstsc connects by that name, the key `TERMSRV/<name>` never changes and one saved credential is reused across all runs.

#### H.1 Workflow change (`windows_2.yml`)

```yaml
      - name: Connect Windows Server to private Tailscale network
        uses: tailscale/github-action@v4
        with:
          authkey: ${{ secrets.TAILSCALE_AUTHKEY }}
          hostname: win-runner          # was: <runner-name>-${{ github.run_id }}
```

Requirements:
- **Use an ephemeral auth key** for `TAILSCALE_AUTHKEY` (create it with the *Ephemeral* option in the Tailscale admin console). An ephemeral node is removed when it goes offline, so the name `win-runner` is free for the next run. With a non-ephemeral key the old offline node keeps the name, the new node becomes `win-runner-1`, and the credential target changes again.
- **One runner at a time.** The workflow already has `concurrency: group: windows-2`, so this holds. If that is removed, two runners will fight over the name.
- Keep `tailscale set --accept-dns=false` on the runner. It does not affect the user's PC; the PC still needs MagicDNS to resolve the name.

#### H.2 Launcher change (`scripts/windows-server-rdp-launcher.ps1`)

1. Use the fixed name instead of deriving it from the run id:

```powershell
# old: $HostName = "<runner-name>-$RunId"
$HostName = 'win-runner'
```

2. When the peer is found, keep the IP for TCP checks but also capture the stable DNS name:

```powershell
$RemoteIp   = [string]$Device.TailscaleIPs[0]
$RemoteHost = ([string]$Device.DNSName).TrimEnd('.')   # e.g. win-runner.<tailnet>.ts.net
```

3. Use `$RemoteHost` for the RDP address, the credential target and the SMB path; keep `$RemoteIp` for `Test-TcpPort`:

```powershell
$CredTarget = "TERMSRV/$RemoteHost"
...
"full address:s:$RemoteHost"
...
$SharePath = "\\$RemoteHost\Shared"
```

4. Make the password optional — do not throw when it is empty:

```powershell
# remove/replace this guard:
# if ([string]::IsNullOrWhiteSpace($RdpPassword) -or $RdpPassword -like 'PASTE_*') { throw ... }
$HasRdpPassword = -not [string]::IsNullOrWhiteSpace($RdpPassword) -and $RdpPassword -notlike 'PASTE_*'
```

5. Only write a credential when a password was supplied; otherwise rely on the existing `TERMSRV/<host>` entry:

```powershell
if ($HasRdpPassword) {
    # cmdkey /add ... (existing block), target TERMSRV/$RemoteHost
} else {
    Write-Host "Using existing saved credential for $CredTarget."
}
```

#### H.3 One-time setup on the PC

Either:
- put the password in `$RdpPassword` **once**, run the launcher once, then clear it — the launcher writes `TERMSRV/<host>` and future runs skip the write; **or**
- connect manually once with `mstsc /v:win-runner.<tailnet>.ts.net`, tick **Remember me**, and the credential is stored as a Domain credential.

Keep `authentication level:i:0` and `promptcredentialonce:i:0` from section D. Without them the per-run certificate warning can still cause a prompt even with a valid saved credential.

#### H.4 Verification

```powershell
# on the PC: name must resolve to the runner's 100.x address
Resolve-DnsName win-runner.<tailnet>.ts.net

# after the first save
cmdkey /list:TERMSRV/win-runner.<tailnet>.ts.net
```

Success: the entry exists once, and later runs open RDP with no password prompt and no `$RdpPassword` value in the script.

#### H.5 Caveats

- If MagicDNS is disabled on the PC, `win-runner...` will not resolve and `.rdp` will fail. Keep the IP-based design in that case, or add a hosts entry (not recommended, the IP changes).
- If the tailnet name differs, use the real `DNSName` from `tailscale status --json`; do not hard-code the example above.
- If the auth key is not ephemeral, expect `win-runner-1`, `win-runner-2`, ... and the prompt to return. Fix the key, not the script.

#### H.6 Starting the runner on this branch

The launcher now dispatches the workflow from the branch instead of `main`:

```powershell
$Workflow = 'windows_2.yml'
$Branch   = 'winrun'
```

It also verifies the branch exists on GitHub before dispatching:

```powershell
$BranchRef = [uri]::EscapeDataString($Branch)
Invoke-RestMethod -Uri "$Api/git/ref/heads/$BranchRef" -Headers $Headers -Method Get | Out-Null
```

`workflow_dispatch` can only target a ref that exists on GitHub, so **push the branch first**:

```powershell
git push -u origin winrun
```

Without the push the launcher stops with `Branch 'winrun' does not exist on GitHub`. **Merging is optional:** keep `$Branch = 'winrun'` and the runner keeps starting from this branch. Set it back to `main` only if you later merge.

### I. Taskbar settings (already added to the workflow)

Captured from the live `runneradmin` desktop and added as a step **Configure taskbar (captured from the working desktop)** right after the theme step:

| Setting | Registry value | Captured state |
|---|---|---|
| Small icons | `TaskbarSmallIcons = 1` | on |
| Combine buttons | `TaskbarGlomLevel = 2` | never combine |
| Taskbar animations | `TaskbarAnimations = 0` | off |
| Cortana button | `ShowCortanaButton = 1` | shown |
| Seconds in clock | `ShowSecondsInSystemClock = 0` | off |
| Position | `StuckRects3 Settings[12] = 3` | bottom |
| Auto-hide | `StuckRects3 Settings[8] &= 0xFE` | off |

Notes:
- `StuckRects3` is a binary blob; the step keeps the existing geometry and only forces the bottom edge and auto-hide off, so it is resolution-independent.
- `SearchboxTaskbarMode` and `ShowTaskViewButton` were absent in the captured profile (Windows defaults), so the step does not write them.
- Pinned taskbar shortcuts (File Explorer, Firefox, Google Chrome) are **not** reproduced by the registry step. Add them separately if they are wanted.
- Explorer is restarted only if it is already running; otherwise the values apply at the next RDP sign-in.

---

## 7. Acceptance criteria

The issue is fixed when all of these are true:

1. On the runner: `tailscale status --json` shows the PC peer with a non-empty `CurAddr`.
2. `tailscale ping <pc-name>` prints `via <public-ip>:<port>` (not `via DERP(...)`).
3. `tailscale ping` RTT is stable and the path remains direct for 10+ minutes.
4. RDP event log `Microsoft-Windows-RemoteDesktopServices-RdpCoreTS/Operational` does **not** keep flipping to "optimize for the minimum use of network bandwidth".
5. YouTube 1080p plays smoothly for 5+ minutes.
6. `tailscale netcheck` on the PC reports `portmap: yes` (or the VM has a public IP so this no longer matters).

For the password prompt specifically:
7. `cmdkey /list:TERMSRV/<current-target>` shows an entry for the address mstsc actually connected to, and the session opens without a credential dialog.
8. If section H is adopted: `TERMSRV/<stable-host>` exists once, `$RdpPassword` is empty in the launcher, and later runs still open RDP with no prompt.

---

## 8. Commands used for diagnosis (reproducible)

```powershell
# Path / relay state
tailscale status
tailscale status --json | ConvertFrom-Json
tailscale ping --c 20 <pc-name>
tailscale netcheck
tailscale debug peer-endpoint-changes <pc-name>   # endpoint history, incl. NAT port changes

# VM facts
Get-CimInstance Win32_VideoController
Get-CimInstance Win32_ComputerSystem
Get-CimInstance Win32_OperatingSystem
Invoke-RestMethod -Headers @{Metadata='true'} -Uri 'http://169.254.169.254/metadata/instance?api-version=2021-02-01'

# RDP behaviour
Get-WinEvent -LogName 'Microsoft-Windows-RemoteDesktopServices-RdpCoreTS/Operational' -MaxEvents 40
Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server\WinStations\RDP-Tcp'
netstat -ano -p UDP | Select-String ':3389'

# Throughput (Tailscale adapter)
$a = Get-NetAdapterStatistics -Name 'Tailscale'; Start-Sleep 10
$b = Get-NetAdapterStatistics -Name 'Tailscale'
"TX {0:N2} Mbps" -f ((($b.SentBytes-$a.SentBytes)*8/10)/1MB)
```

---

## 9. Plain-English glossary (for the human)

- **NAT** — your home router's front desk. Devices inside can call out and get replies; outsiders can't call in unless the desk has a rule.
- **UPnP / NAT-PMP** — a way for an app (Tailscale) to *ask the router* to open a door and keep it open. If the router allows it, direct connections "just work".
- **Port forward** — doing that door-opening by hand: "send UDP port 41641 to my PC".
- **Symmetric NAT** — the router opens a *different* door for every destination. The other side can't guess which door to knock on, so direct connections fail.
- **DERP relay** — Tailscale's fallback: both sides connect to a Tailscale server, which forwards the traffic. It works, but it is slower and narrower, so video stutters.
- **Direct connection** — both sides talk straight to each other. Faster and wider; video is smooth.
- **Static IP** — a permanent internet address. **Not required** for any of this.
- **UDP 41641** — the port Tailscale uses for its direct tunnel.

Think of it as: *direct = phone call between two people; DERP = both calling a switchboard operator who repeats everything.* Video over the switchboard gets choppy.

---

## 10. Appendix: hiding the `hosted-compute-agent` console window (instructions for ChatGPT)

**Added:** 2026-12-04. **Audience:** ChatGPT / the next agent working on this machine.

### 10.1 What it is and what is safe to do

The runner image runs GitHub's **Hosted Compute Agent**:

| Item | Value |
|---|---|
| Process | `hosted-compute-agent` (PID 6320 at the time of writing) |
| Binary | `C:\ProgramData\GitHub\HostedComputeAgent\hosted-compute-agent` (no `.exe` extension, ~16 MB) |
| Launched by | Scheduled task `\HostedComputeAgent` (user `runneradmin`, `RunLevel Highest`, `LogonType Interactive`) |
| Session | 2 (the interactive RDP session) |
| Window | Console window titled with the binary path, handle `131622` at the time |
| Function | Manages the hosted runner/VM lifecycle; the RDP/Tailscale connection depends on it staying up |

**Safe:** hide the console **window** (cosmetic; the process keeps running, logging, and talking to GitHub).
**Not safe:** stop, suspend, kill, or otherwise disrupt the process. Do not attempt to make the *process* invisible to the OS/Task Manager — that is a concealment/rootkit technique, is unnecessary for this goal, and can interfere with GitHub's management of the runner. Hiding a window does not hide the process.

### 10.2 Method used

This is the same Win32 call Process Hacker's "hide window" uses: **`user32!ShowWindowAsync(hWnd, SW_HIDE)`**. No injection, no process modification.

Steps actually performed:

1. `Get-Process 'hosted-compute-agent'` → PID 6320, `MainWindowHandle = 131622`.
2. `GetWindowThreadProcessId(131622)` → PID 6320 (confirmed the window belongs to the agent, not `conhost.exe`).
3. `ShowWindowAsync(131622, 0)` where `0` = `SW_HIDE`.
4. `IsWindowVisible(131622)` → `True` before, `False` after. Process stayed alive with `Responding = True`.

Window handles are assigned at runtime and **change on every launch** — never hardcode one; enumerate by PID each time.

### 10.3 Copy-paste hide script (Windows PowerShell 5.1+)

```powershell
Add-Type @"
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
public static class Win {
    public delegate bool EnumWindowsProc(IntPtr hWnd, IntPtr lParam);
    [DllImport("user32.dll")] static extern bool EnumWindows(EnumWindowsProc cb, IntPtr lParam);
    [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint pid);
    [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr hWnd);
    [DllImport("user32.dll")] public static extern bool ShowWindowAsync(IntPtr hWnd, int nCmdShow);

    public static List<IntPtr> GetWindows(uint pid) {
        var list = new List<IntPtr>();
        EnumWindows(delegate(IntPtr h, IntPtr l) {
            uint p;
            GetWindowThreadProcessId(h, out p);
            if (p == pid) list.Add(h);
            return true;
        }, IntPtr.Zero);
        return list;
    }
}
"@

$p = Get-Process 'hosted-compute-agent' -ErrorAction Stop
foreach ($h in [Win]::GetWindows([uint32]$p.Id)) {
    if ([Win]::IsWindowVisible($h)) {
        [void][Win]::ShowWindowAsync($h, 0)   # SW_HIDE
    }
}

# Verify
Get-Process -Id $p.Id | Select-Object Id, ProcessName, Responding | Format-List
```

### 10.4 Undo (show the window again)

```powershell
$p = Get-Process 'hosted-compute-agent' -ErrorAction Stop
foreach ($h in [Win]::GetWindows([uint32]$p.Id)) {
    if (-not [Win]::IsWindowVisible($h)) {
        [void][Win]::ShowWindowAsync($h, 5)   # SW_SHOW
    }
}
```

Useful `nCmdShow` constants: `SW_HIDE = 0`, `SW_SHOWNORMAL = 1`, `SW_SHOW = 5`, `SW_MINIMIZE = 6`, `SW_RESTORE = 9`.

### 10.5 Gotchas

- **Same session/desktop required.** This worked because the shell and the agent are both in session 2. A window in another session (e.g., session 0 service UI) cannot be touched this way.
- **`MainWindowHandle` becomes `0` after hiding.** That is expected — .NET only reports visible top-level windows. The `EnumWindows`-based script above still finds the hidden window, which is why undo works.
- **Console windows are usually owned by `conhost.exe`** for classic console apps. Here the owner was the agent itself, but for other apps check the owner PID and hide that instead.
- **Not persistent.** A reboot or restart of the `HostedComputeAgent` task creates a new console window; re-run the hide script. Setting the scheduled task's `Hidden` flag does **not** hide its console window — it only hides the task from the Task Scheduler UI, so do not bother (and do not edit GitHub's task without a good reason).
- **Optional watcher:** if the window keeps coming back, register a logon-triggered scheduled task that runs the loop every 10–30 s with a visibility check. Not applied; only add with the user's approval.
- **Verification that nothing broke:** `Get-Process 'hosted-compute-agent'` is still present and `Responding`, `Get-ScheduledTask HostedComputeAgent` is still `Running`, and new entries keep appearing under `C:\ProgramData\GitHub\HostedComputeAgent\Logs`.


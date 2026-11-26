# Productify Gamezone, "player account" mode for Windows Home (and Pro without GPU partitioning).
# The renter plays in a hidden standard Windows account on the host's PC, streamed by Apollo
# (a Sunshine fork with a built-in virtual display) with ViGEmBus for controllers.
# STATUS: v0.0.1 test snapshot (2026-11-26). Run as Administrator (the agent service runs it as SYSTEM).
#
#   .\player-account.ps1 -Action Install   [-DryRun]   Apollo + ViGEmBus + Steam, the hidden account, lockdowns
#   .\player-account.ps1 -Action Start -Session abc123  Sign the host out, sign the player account in (auto-logon)
#   .\player-account.ps1 -Action Stop  -Session abc123  Sign the player out, wipe its profile and Steam login, hand back
#   .\player-account.ps1 -Action Status                 JSON: what is installed and who is signed in
#   .\player-account.ps1 -Action Uninstall [-DryRun]    Remove the account, every lock-down rule and auto-logon
#
# What the lockdowns do (and don't): the player account is a standard user; it is denied the host's
# profile folders and every other fixed NTFS drive; a firewall rule blocks it from the home network
# (private, link-local and CGNAT ranges) while the internet and the stream still work; its profile is
# deleted after every rental. Windows Home has no AppLocker / multi-app kiosk, so programs are not
# restricted inside the player's own account. Not a security boundary like the Hyper-V mode.

param(
  [Parameter(Mandatory)][ValidateSet("Install", "Start", "Stop", "Status", "Uninstall")] [string]$Action,
  [ValidatePattern('^[A-Za-z0-9-]{1,40}$')] [string]$Session = "",
  [string]$WorkDir = "$env:ProgramData\Productify\Gamezone",
  [string]$PlayerName = "ProductifyPlayer",
  [switch]$DryRun
)

$ErrorActionPreference = "Stop"
$ApolloUrl = "https://github.com/ClassicOldSong/Apollo/releases/download/v0.4.6/Apollo-0.4.6.exe"
$ViGEmUrl = "https://github.com/nefarius/ViGEmBus/releases/download/v1.22.0/ViGEmBus_1.22.0_x64_x86_arm64.exe"
$SteamUrl = "https://cdn.cloudflare.steamstatic.com/client/installer/SteamSetup.exe"
$CredFile = Join-Path $WorkDir "player.cred"
$StateFile = Join-Path $WorkDir "player-state.json"
$FwRule = "Productify Gamezone - player cannot reach the home network"
$HomeRanges = @("10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "169.254.0.0/16", "100.64.0.0/10", "fc00::/7", "fe80::/10")
$WinlogonKey = "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon"

function Say([string]$m) { Write-Host "[gamezone] $m" }
function Do-Step([string]$what, [scriptblock]$act) {
  if ($DryRun) { Say "would: $what"; return }
  Say $what; & $act
}

function Assert-Admin {
  $id = [Security.Principal.WindowsIdentity]::GetCurrent()
  if (-not ([Security.Principal.WindowsPrincipal]$id).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    if ($DryRun) { Say "(not Administrator: dry run only)"; return }
    throw "Run as Administrator." }
}

Add-Type -AssemblyName System.Security

# ---------- auto-logon password kept as an LSA secret (not plain text in the registry) ----------
Add-Type -ErrorAction SilentlyContinue -TypeDefinition @"
using System; using System.Runtime.InteropServices;
public static class PfyLsa {
  [StructLayout(LayoutKind.Sequential)] struct LSA_UNICODE_STRING { public ushort Length; public ushort MaximumLength; public IntPtr Buffer; }
  [StructLayout(LayoutKind.Sequential)] struct LSA_OBJECT_ATTRIBUTES { public int Length; public IntPtr RootDirectory; public IntPtr ObjectName; public int Attributes; public IntPtr SecurityDescriptor; public IntPtr SecurityQualityOfService; }
  [DllImport("advapi32.dll")] static extern uint LsaOpenPolicy(IntPtr s, ref LSA_OBJECT_ATTRIBUTES a, int access, out IntPtr h);
  [DllImport("advapi32.dll")] static extern uint LsaStorePrivateData(IntPtr h, ref LSA_UNICODE_STRING k, IntPtr d);
  [DllImport("advapi32.dll")] static extern uint LsaStorePrivateData(IntPtr h, ref LSA_UNICODE_STRING k, ref LSA_UNICODE_STRING d);
  [DllImport("advapi32.dll")] static extern uint LsaClose(IntPtr h);
  static LSA_UNICODE_STRING S(string v) { var u = new LSA_UNICODE_STRING(); u.Buffer = Marshal.StringToHGlobalUni(v); u.Length = (ushort)(v.Length * 2); u.MaximumLength = (ushort)(v.Length * 2 + 2); return u; }
  public static void Store(string key, string value) {
    var a = new LSA_OBJECT_ATTRIBUTES(); IntPtr h; uint r = LsaOpenPolicy(IntPtr.Zero, ref a, 0x00000020 | 0x00000004, out h);
    if (r != 0) throw new Exception("LsaOpenPolicy " + r);
    try { var k = S(key); if (value == null) { r = LsaStorePrivateData(h, ref k, IntPtr.Zero); } else { var d = S(value); r = LsaStorePrivateData(h, ref k, ref d); }
          if (r != 0 && value != null) throw new Exception("LsaStorePrivateData " + r); }
    finally { LsaClose(h); }
  }
}
"@

function New-RandomPassword {
  $bytes = New-Object byte[] 24
  [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
  return "Pfy!" + [Convert]::ToBase64String($bytes)
}

function Save-PlayerPassword([string]$pw) {
  New-Item -ItemType Directory -Force -Path $WorkDir | Out-Null
  $enc = [Security.Cryptography.ProtectedData]::Protect([Text.Encoding]::UTF8.GetBytes($pw), $null, "LocalMachine")
  [IO.File]::WriteAllBytes($CredFile, $enc)
  icacls $CredFile /inheritance:r /grant:r "*S-1-5-18:F" "*S-1-5-32-544:F" | Out-Null  # SYSTEM + Administrators only
}

function Get-PlayerPassword {
  $b = [IO.File]::ReadAllBytes($CredFile)
  return [Text.Encoding]::UTF8.GetString([Security.Cryptography.ProtectedData]::Unprotect($b, $null, "LocalMachine"))
}

function Get-PlayerSid {
  $u = Get-LocalUser -Name $PlayerName -ErrorAction SilentlyContinue
  if ($u) { return $u.SID.Value } else { return $null }
}

# ---------- what gets locked: other users' profiles and every other fixed NTFS drive ----------
function Get-LockTargets {
  $targets = @()
  $sysDrive = $env:SystemDrive.TrimEnd(":")
  Get-Volume | Where-Object { $_.DriveType -eq "Fixed" -and $_.FileSystem -eq "NTFS" -and $_.DriveLetter -and "$($_.DriveLetter)" -ne $sysDrive } |
    ForEach-Object { $targets += "$($_.DriveLetter):\" }
  Get-ChildItem "$env:SystemDrive\Users" -Directory -Force -ErrorAction SilentlyContinue |
    Where-Object { $_.Name -notin @("Public", "Default", "Default User", "All Users", $PlayerName) -and -not ($_.Attributes -band [IO.FileAttributes]::ReparsePoint) } |
    ForEach-Object { $targets += $_.FullName }
  return $targets
}

function Install-Download([string]$url, [string]$name) {
  $dir = Join-Path $WorkDir "installers"; New-Item -ItemType Directory -Force -Path $dir | Out-Null
  $f = Join-Path $dir $name
  if (-not (Test-Path $f)) { Invoke-WebRequest -UseBasicParsing -Uri $url -OutFile $f }
  $sig = Get-AuthenticodeSignature $f
  Say "$name signature: $($sig.Status) ($($sig.SignerCertificate.Subject))"
  return $f
}

function Install-All {
  Assert-Admin
  if (-not (Get-Service -Name ApolloService -ErrorAction SilentlyContinue)) {
    Do-Step "install Apollo 0.4.6 (streaming server with a virtual display)" {
      $f = Install-Download $ApolloUrl "Apollo-0.4.6.exe"; Start-Process $f -ArgumentList "/S" -Wait }
  } else { Say "Apollo already installed" }
  if (-not (Get-PnpDevice -FriendlyName "*Virtual Gamepad Emulation Bus*" -ErrorAction SilentlyContinue)) {
    Do-Step "install ViGEmBus 1.22 (virtual controllers)" {
      $f = Install-Download $ViGEmUrl "ViGEmBus_1.22.0.exe"; Start-Process $f -ArgumentList "/qn /norestart" -Wait }
  } else { Say "ViGEmBus already installed" }
  if (-not (Test-Path "${env:ProgramFiles(x86)}\Steam\steam.exe")) {
    Do-Step "install Steam for all users" { $f = Install-Download $SteamUrl "SteamSetup.exe"; Start-Process $f -ArgumentList "/S" -Wait }
  } else { Say "Steam already installed" }

  if (-not (Get-LocalUser -Name $PlayerName -ErrorAction SilentlyContinue)) {
    Do-Step "create the hidden standard account '$PlayerName'" {
      $pw = New-RandomPassword
      New-LocalUser -Name $PlayerName -Password (ConvertTo-SecureString $pw -AsPlainText -Force) -FullName "Productify Gamezone player" `
        -Description "Used only while a Productify renter plays. Created by Productify Node." -PasswordNeverExpires -UserMayNotChangePassword | Out-Null
      Add-LocalGroupMember -SID "S-1-5-32-545" -Member $PlayerName  # Users (not Administrators)
      Save-PlayerPassword $pw
      $hide = "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon\SpecialAccounts\UserList"
      New-Item -Force -Path $hide | Out-Null
      New-ItemProperty -Force -Path $hide -Name $PlayerName -Value 0 -PropertyType DWord | Out-Null
    }
  } else { Say "account '$PlayerName' already exists" }

  $sid = Get-PlayerSid
  foreach ($t in Get-LockTargets) {
    Do-Step "deny '$PlayerName' access to $t" { icacls $t /deny "*${sid}:(OI)(CI)F" /C /Q | Out-Null }
  }
  if (-not (Get-NetFirewallRule -DisplayName $FwRule -ErrorAction SilentlyContinue)) {
    Do-Step "firewall: '$PlayerName' can't reach the home network ($($HomeRanges -join ', '))" {
      New-NetFirewallRule -DisplayName $FwRule -Direction Outbound -Action Block -RemoteAddress $HomeRanges `
        -LocalUser "D:(A;;CC;;;$sid)" -Profile Any | Out-Null }
  } else { Say "firewall rule already present" }
  Write-State @{ installed = (-not $DryRun); locked = @(Get-LockTargets) }
  Get-Status
}

# ---------- rentals: switch the PC's screen to the player account and back ----------
# Windows Home has no quser.exe / logoff.exe, so sessions are listed and signed out through the WTS API.
Add-Type -ErrorAction SilentlyContinue -TypeDefinition @"
using System; using System.Collections.Generic; using System.Runtime.InteropServices;
public static class PfyWts {
  [StructLayout(LayoutKind.Sequential)] struct WTS_SESSION_INFO { public int SessionId; public IntPtr WinStationName; public int State; }
  [DllImport("wtsapi32.dll")] static extern bool WTSEnumerateSessions(IntPtr h, int r, int v, out IntPtr info, out int count);
  [DllImport("wtsapi32.dll", CharSet = CharSet.Unicode)] static extern bool WTSQuerySessionInformation(IntPtr h, int id, int cls, out IntPtr buf, out int len);
  [DllImport("wtsapi32.dll")] static extern void WTSFreeMemory(IntPtr p);
  [DllImport("wtsapi32.dll")] public static extern bool WTSLogoffSession(IntPtr h, int id, bool wait);
  public static List<string> Sessions() {
    var res = new List<string>(); IntPtr info; int n;
    if (!WTSEnumerateSessions(IntPtr.Zero, 0, 1, out info, out n)) return res;
    int size = Marshal.SizeOf(typeof(WTS_SESSION_INFO));
    for (int i = 0; i < n; i++) {
      var s = (WTS_SESSION_INFO)Marshal.PtrToStructure(new IntPtr(info.ToInt64() + i * size), typeof(WTS_SESSION_INFO));
      IntPtr b; int l; string user = "";
      if (WTSQuerySessionInformation(IntPtr.Zero, s.SessionId, 5 /*WTSUserName*/, out b, out l)) { user = Marshal.PtrToStringUni(b); WTSFreeMemory(b); }
      if (!string.IsNullOrEmpty(user)) res.Add(s.SessionId + "|" + user);
    }
    WTSFreeMemory(info); return res;
  }
}
"@

function Get-ConsoleSessions {
  return @([PfyWts]::Sessions() | ForEach-Object { $p = $_ -split '\|', 2; [pscustomobject]@{ id = [int]$p[0]; user = $p[1] } })
}

function Close-WinSession([int]$id) { [void][PfyWts]::WTSLogoffSession([IntPtr]::Zero, $id, $false) }

function Set-AutoLogon([bool]$on) {
  if ($on) {
    Set-ItemProperty $WinlogonKey -Name AutoAdminLogon -Value "1"
    Set-ItemProperty $WinlogonKey -Name ForceAutoLogon -Value "1"
    Set-ItemProperty $WinlogonKey -Name DefaultUserName -Value $PlayerName
    Set-ItemProperty $WinlogonKey -Name DefaultDomainName -Value $env:COMPUTERNAME
    Remove-ItemProperty $WinlogonKey -Name DefaultPassword -ErrorAction SilentlyContinue
    [PfyLsa]::Store("DefaultPassword", (Get-PlayerPassword))
  } else {
    Set-ItemProperty $WinlogonKey -Name AutoAdminLogon -Value "0"
    Remove-ItemProperty $WinlogonKey -Name ForceAutoLogon -ErrorAction SilentlyContinue
    Remove-ItemProperty $WinlogonKey -Name DefaultPassword -ErrorAction SilentlyContinue
    try { [PfyLsa]::Store("DefaultPassword", $null) } catch { }
    $prev = (Read-State).host_user
    if ($prev) { Set-ItemProperty $WinlogonKey -Name DefaultUserName -Value $prev }
  }
}

function Start-Rental {
  Assert-Admin
  if (-not (Get-PlayerSid) -and -not $DryRun) { throw "Run -Action Install first." }
  $others = Get-ConsoleSessions | Where-Object { $_.user -ne $PlayerName }
  $hostUser = (Get-ItemProperty $WinlogonKey -Name DefaultUserName -ErrorAction SilentlyContinue).DefaultUserName
  Write-State @{ session = $Session; started = (Get-Date).ToString("o"); host_user = $hostUser }
  Do-Step "turn on auto sign-in for '$PlayerName'" { Set-AutoLogon $true }
  foreach ($s in $others) {
    Do-Step "sign out '$($s.user)' (session $($s.id)); Windows then signs '$PlayerName' in" { Close-WinSession $s.id }
  }
  if (-not $others) { Do-Step "nobody signed in: lock screen will sign '$PlayerName' in" { } }
  Get-Status
}

function Stop-Rental {
  Assert-Admin
  Do-Step "turn off auto sign-in" { Set-AutoLogon $false }
  foreach ($s in (Get-ConsoleSessions | Where-Object { $_.user -eq $PlayerName })) {
    Do-Step "sign '$PlayerName' out (session $($s.id))" { Close-WinSession $s.id }
  }
  Do-Step "wait for the sign-out, then delete the player's profile" {
    for ($i = 0; $i -lt 30 -and (Get-ConsoleSessions | Where-Object { $_.user -eq $PlayerName }); $i++) { Start-Sleep 2 }
    $sid = Get-PlayerSid
    Get-CimInstance Win32_UserProfile | Where-Object { $_.SID -eq $sid } | Remove-CimInstance
  }
  # Steam keeps logins machine-wide (Program Files), so the renter's Steam sign-in is removed too.
  $steam = "${env:ProgramFiles(x86)}\Steam"
  Do-Step "remove the renter's Steam sign-in" {
    foreach ($f in @("config\loginusers.vdf", "config\config.vdf", "local.vdf")) { Remove-Item -Force -ErrorAction SilentlyContinue (Join-Path $steam $f) }
    Remove-Item -Recurse -Force -ErrorAction SilentlyContinue (Join-Path $steam "userdata")
  }
  Write-State @{ session = ""; stopped = (Get-Date).ToString("o") }
  Get-Status
}

function Uninstall-All {
  Assert-Admin
  Stop-Rental
  $sid = Get-PlayerSid
  if ($sid) {
    foreach ($t in @((Read-State).locked) + @(Get-LockTargets) | Select-Object -Unique) {
      if ($t) { Do-Step "remove the deny rule on $t" { icacls $t /remove:d "*$sid" /C /Q | Out-Null } }
    }
  }
  Do-Step "remove the firewall rule" { Get-NetFirewallRule -DisplayName $FwRule -ErrorAction SilentlyContinue | Remove-NetFirewallRule }
  Do-Step "delete the account '$PlayerName'" {
    Remove-LocalUser -Name $PlayerName -ErrorAction SilentlyContinue
    Remove-ItemProperty "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon\SpecialAccounts\UserList" -Name $PlayerName -ErrorAction SilentlyContinue
    Remove-Item -Force -ErrorAction SilentlyContinue $CredFile, $StateFile
  }
  Say "Apollo, ViGEmBus and Steam are left installed (remove them in Settings > Apps if wanted)."
}

# ---------- state + status ----------
function Read-State { if (Test-Path $StateFile) { Get-Content $StateFile -Raw | ConvertFrom-Json } else { [pscustomobject]@{} } }
function Write-State([hashtable]$h) {
  if ($DryRun) { return }
  New-Item -ItemType Directory -Force -Path $WorkDir | Out-Null
  $cur = @{}; (Read-State).PSObject.Properties | ForEach-Object { $cur[$_.Name] = $_.Value }
  foreach ($k in $h.Keys) { $cur[$k] = $h[$k] }
  $cur | ConvertTo-Json -Compress | Set-Content -Path $StateFile -Encoding UTF8
}

function Get-Status {
  $al = (Get-ItemProperty $WinlogonKey -Name AutoAdminLogon -ErrorAction SilentlyContinue).AutoAdminLogon
  [pscustomobject]@{
    apollo        = [bool](Get-Service -Name ApolloService -ErrorAction SilentlyContinue)
    vigembus      = [bool](Get-PnpDevice -FriendlyName "*Virtual Gamepad Emulation Bus*" -ErrorAction SilentlyContinue)
    steam         = (Test-Path "${env:ProgramFiles(x86)}\Steam\steam.exe")
    player        = [bool](Get-PlayerSid)
    firewall_rule = [bool](Get-NetFirewallRule -DisplayName $FwRule -ErrorAction SilentlyContinue)
    lock_targets  = @(Get-LockTargets)
    auto_logon    = ($al -eq "1")
    signed_in     = @(Get-ConsoleSessions | ForEach-Object { $_.user })
    session       = (Read-State).session
    dry_run       = [bool]$DryRun
  } | ConvertTo-Json -Compress
}

switch ($Action) {
  "Install"   { Install-All }
  "Start"     { if (-not $Session) { throw "-Session is required" }; Start-Rental }
  "Stop"      { Stop-Rental }
  "Status"    { Get-Status }
  "Uninstall" { Uninstall-All }
}

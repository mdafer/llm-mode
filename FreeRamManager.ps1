#Requires -Version 5.1
<#
.SYNOPSIS
  Free RAM Manager - closes the apps you don't need while running a local LLM, and brings them
  back afterwards.

.DESCRIPTION
  Close apps   : lists running apps (biggest memory users first), you confirm which to close,
                 they are closed gracefully (forced only if needed) and remembered.
  Relaunch apps: lists the apps Free RAM Manager closed plus your enabled startup apps that aren't
                 running, you confirm which to launch, they are started again. Works any time,
                 e.g. to bring back startup apps that crashed or that you quit, without a restart.

.PARAMETER List
  Print what Close apps / Relaunch apps would offer, without opening the window or changing anything.

.NOTES
  Run with Windows PowerShell 5.1 (powershell.exe). Use "Free RAM Manager.cmd" or the shortcut
  created by Install-Shortcut.ps1.
#>
[CmdletBinding()]
param([switch]$List)

Add-Type -AssemblyName System.Windows.Forms, System.Drawing, Microsoft.VisualBasic

if (-not ('FreeRamNative' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;

public static class FreeRamNative {
    private delegate bool EnumWindowsProc(IntPtr hWnd, IntPtr lParam);
    [DllImport("user32.dll")] private static extern bool EnumWindows(EnumWindowsProc cb, IntPtr lParam);
    [DllImport("user32.dll")] private static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint pid);
    [DllImport("user32.dll")] private static extern bool IsWindowVisible(IntPtr hWnd);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern int GetWindowTextLength(IntPtr hWnd);
    [DllImport("user32.dll")] private static extern IntPtr GetWindow(IntPtr hWnd, uint cmd);
    [DllImport("user32.dll", EntryPoint = "GetWindowLongW")] private static extern int GetWindowLong(IntPtr hWnd, int idx);
    [DllImport("user32.dll")] private static extern bool PostMessage(IntPtr hWnd, uint msg, IntPtr w, IntPtr l);
    [DllImport("dwmapi.dll")] private static extern int DwmGetWindowAttribute(IntPtr hWnd, int attr, out int val, int size);
    [DllImport("kernel32.dll")] public static extern IntPtr GetConsoleWindow();
    [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hWnd, int cmd);
    [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();

    // A window the user would see in Alt+Tab: visible, titled, unowned, not a tool window, not cloaked.
    private static bool IsAppWindow(IntPtr h) {
        if (!IsWindowVisible(h)) return false;
        if (GetWindow(h, 4) != IntPtr.Zero) return false;          // GW_OWNER
        if (GetWindowTextLength(h) == 0) return false;
        if ((GetWindowLong(h, -20) & 0x80) != 0) return false;      // WS_EX_TOOLWINDOW
        int cloaked;
        if (DwmGetWindowAttribute(h, 14, out cloaked, 4) == 0 && cloaked != 0) return false;
        return true;
    }

    // pid -> number of app windows it owns
    public static Dictionary<int, int> AppWindowCounts() {
        var d = new Dictionary<int, int>();
        EnumWindowsProc cb = delegate(IntPtr h, IntPtr l) {
            if (IsAppWindow(h)) {
                uint pid; GetWindowThreadProcessId(h, out pid);
                int k = (int)pid, c;
                d.TryGetValue(k, out c);
                d[k] = c + 1;
            }
            return true;
        };
        EnumWindows(cb, IntPtr.Zero);
        GC.KeepAlive(cb);
        return d;
    }

    // Politely ask every app window of these processes to close (same as clicking X).
    public static int CloseAppWindows(int[] pids) {
        var set = new Dictionary<uint, bool>();
        foreach (int p in pids) set[(uint)p] = true;
        int n = 0;
        EnumWindowsProc cb = delegate(IntPtr h, IntPtr l) {
            uint pid; GetWindowThreadProcessId(h, out pid);
            if (set.ContainsKey(pid) && IsAppWindow(h)) { PostMessage(h, 0x0010, IntPtr.Zero, IntPtr.Zero); n++; }
            return true;
        };
        EnumWindows(cb, IntPtr.Zero);
        GC.KeepAlive(cb);
        return n;
    }
}
'@
}

# ----------------------------------------------------------------------------------------------
# Paths, config, state
# ----------------------------------------------------------------------------------------------
$script:AppName    = 'Free RAM Manager'
$script:AppDir     = $PSScriptRoot
$script:ConfigPath = Join-Path $script:AppDir 'config.json'
$script:StateDir   = Join-Path $env:LOCALAPPDATA 'FreeRamManager'
# Earlier versions were called "LLM Mode" and kept their state in %LOCALAPPDATA%\LLMMode: carry it over once.
$oldStateDir = Join-Path $env:LOCALAPPDATA 'LLMMode'
if ((Test-Path -LiteralPath $oldStateDir) -and -not (Test-Path -LiteralPath $script:StateDir)) {
    try { Move-Item -LiteralPath $oldStateDir -Destination $script:StateDir -ErrorAction Stop } catch { }
}
$script:StatePath  = Join-Path $script:StateDir 'state.json'
$script:ServiceAppsPath = Join-Path $script:StateDir 'service-apps.json'   # apps seen started by their service
$script:WinDir     = $env:WINDIR.TrimEnd('\') + '\'

$script:DefaultConfig = [ordered]@{
    keep                   = @('ollama*', 'LM Studio', 'lms', 'llama*', 'koboldcpp*', 'jan', 'GPT4All*', 'Msty*',
                               'AnythingLLM', 'python*', 'node', 'uv', 'Docker Desktop', 'com.docker.*',
                               'Code', 'Code - Insiders', 'VSCodium', 'Cursor', 'Windsurf', 'claude', 'WindowsTerminal',
                               'OpenConsole', 'pwsh')
    protected              = @('explorer', 'RtkAudUService64', 'RtkAudioService*', 'RAVBg64', 'RAVCpl64',
                               'WavesSvc64', 'WavesSysSvc64', 'igfx*', 'IntelGraphics*', 'IGCC*',
                               'NVDisplay.Container', 'nvcontainer', 'ETDCtrl', 'ETDTouch', 'SynTP*')
    gracefulTimeoutSeconds = 8
    askBeforeForceClose    = $true
}

function Get-Config {
    $cfg = [ordered]@{}
    foreach ($k in $script:DefaultConfig.Keys) { $cfg[$k] = $script:DefaultConfig[$k] }
    if (Test-Path -LiteralPath $script:ConfigPath) {
        try {
            $j = Get-Content -LiteralPath $script:ConfigPath -Raw | ConvertFrom-Json
            foreach ($p in $j.PSObject.Properties) { if ($p.Name -notlike '_*') { $cfg[$p.Name] = $p.Value } }
        } catch {
            Write-Warning "config.json could not be read, using defaults: $($_.Exception.Message)"
        }
    }
    [pscustomobject]$cfg
}

function Get-State {
    if (Test-Path -LiteralPath $script:StatePath) {
        try {
            $s = Get-Content -LiteralPath $script:StatePath -Raw | ConvertFrom-Json
            if ($s) { return $s }
        } catch { }
    }
    [pscustomobject]@{ since = $null; closed = @(); closedCount = 0; freedBytes = 0; lastMessage = $null }
}

function Save-State($State) {
    New-Item -ItemType Directory -Force -Path $script:StateDir | Out-Null
    $State | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $script:StatePath -Encoding UTF8
}

# ----------------------------------------------------------------------------------------------
# Helpers
# ----------------------------------------------------------------------------------------------
function Format-Bytes([double]$Bytes) {
    if ($Bytes -ge 1GB) { return '{0:N1} GB' -f ($Bytes / 1GB) }
    if ($Bytes -ge 1MB) { return '{0:N0} MB' -f ($Bytes / 1MB) }
    '{0:N0} KB' -f ($Bytes / 1KB)
}

function Get-MemoryStatus {
    $ci = New-Object Microsoft.VisualBasic.Devices.ComputerInfo
    [pscustomobject]@{ Total = [double]$ci.TotalPhysicalMemory; Available = [double]$ci.AvailablePhysicalMemory }
}

function Test-UnderWindows([string]$Path) {
    $Path -and $Path.StartsWith($script:WinDir, [StringComparison]::OrdinalIgnoreCase)
}

function Test-NameMatch([string]$Name, $Patterns) {
    if (-not $Name) { return $false }
    foreach ($p in @($Patterns)) { if ($p -and $Name -like $p) { return $true } }
    $false
}

$script:NameCache = @{}
function Get-DisplayName([string]$Exe, [string]$Fallback) {
    if (-not $Exe) { return $Fallback }
    $k = $Exe.ToLowerInvariant()
    if ($script:NameCache.ContainsKey($k)) { return $script:NameCache[$k] }
    $n = $null
    try {
        $vi = [Diagnostics.FileVersionInfo]::GetVersionInfo($Exe)
        $n = $vi.FileDescription
        if (-not $n -or $n.Trim().Length -lt 2) { $n = $vi.ProductName }
        if ($n -match 'Operating System|\\') { $n = $null }
        if ($n) { $n = $n -replace '\.(exe|dll)$', '' }
    } catch { }
    if (-not $n -or -not $n.Trim()) {
        $n = if ($Fallback) { $Fallback } else { [IO.Path]::GetFileNameWithoutExtension($Exe) }
    }
    $n = $n.Trim()
    $script:NameCache[$k] = $n
    $n
}

# Split "C:\Program Files\App\app.exe" --flag  /  C:\Program Files\App\app.exe -x  into exe + arguments.
function Split-CommandLine([string]$Cmd) {
    $Cmd = [Environment]::ExpandEnvironmentVariables([string]$Cmd).Trim()
    if (-not $Cmd) { return $null }
    if ($Cmd.StartsWith('"')) {
        $end = $Cmd.IndexOf('"', 1)
        if ($end -gt 1) {
            return [pscustomobject]@{ Exe = $Cmd.Substring(1, $end - 1); Arguments = $Cmd.Substring($end + 1).Trim() }
        }
    }
    $parts = $Cmd -split ' '
    for ($i = 1; $i -le $parts.Count; $i++) {
        $cand = ($parts | Select-Object -First $i) -join ' '
        foreach ($c in @($cand, "$cand.exe")) {
            if ($c -match '^[a-zA-Z]:\\' -and [IO.File]::Exists($c)) {
                return [pscustomobject]@{ Exe = $c; Arguments = (($parts | Select-Object -Skip $i) -join ' ').Trim() }
            }
        }
    }
    $first = $parts[0]
    $resolved = Get-Command $first -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($resolved) { $first = $resolved.Source }
    [pscustomobject]@{ Exe = $first; Arguments = (($parts | Select-Object -Skip 1) -join ' ').Trim() }
}

# --- Packaged (Microsoft Store / MSIX) apps ---------------------------------------------------
# Plain snapshots, not live AppxPackage objects: a Store app that is closed often installs its pending
# update right away, and the old package object then reports a null InstallLocation.
$script:AppxCache = $null
function Get-AppxPackagesCached {
    if ($null -eq $script:AppxCache) {
        $list = New-Object Collections.ArrayList
        try {
            foreach ($p in Get-AppxPackage -ErrorAction Stop) {
                $loc = [string]$p.InstallLocation
                if (-not $loc) { continue }
                [void]$list.Add([pscustomobject]@{ Name = [string]$p.Name; PackageFamilyName = [string]$p.PackageFamilyName; InstallLocation = $loc })
            }
        } catch { }
        $script:AppxCache = $list.ToArray()
    }
    $script:AppxCache
}

$script:StartAppsCache = $null
function Get-StartAppName([string]$Aumid) {
    if ($null -eq $script:StartAppsCache) {
        $script:StartAppsCache = @{}
        try { foreach ($a in Get-StartApps -ErrorAction Stop) { $script:StartAppsCache[$a.AppID] = $a.Name } } catch { }
    }
    $script:StartAppsCache[$Aumid]
}

function Get-AppxManifest($Package) {
    try { [xml](Get-Content -LiteralPath (Join-Path $Package.InstallLocation 'AppxManifest.xml') -Raw -ErrorAction Stop) }
    catch { $null }
}

# AUMID (PackageFamilyName!AppId) for an exe inside C:\Program Files\WindowsApps, used to relaunch it.
function Get-AumidForExe([string]$Exe) {
    if (-not $Exe -or $Exe -notmatch '\\WindowsApps\\') { return $null }
    foreach ($p in Get-AppxPackagesCached) {
        if (-not $p.InstallLocation) { continue }
        $root = ([string]$p.InstallLocation).TrimEnd('\') + '\'
        if (-not $Exe.StartsWith($root, [StringComparison]::OrdinalIgnoreCase)) { continue }
        $rel = $Exe.Substring($root.Length)
        $m = Get-AppxManifest $p
        if (-not $m) { return $null }
        $apps = @($m.SelectNodes("//*[local-name()='Application']"))
        $app = $apps | Where-Object { ($_.GetAttribute('Executable') -replace '/', '\') -ieq $rel } | Select-Object -First 1
        if (-not $app) { $app = $apps | Select-Object -First 1 }
        if ($app) { return "$($p.PackageFamilyName)!$($app.GetAttribute('Id'))" }
    }
    $null
}

# ----------------------------------------------------------------------------------------------
# Startup apps (Run keys, Startup folders, packaged-app startup tasks) with their enabled state
# ----------------------------------------------------------------------------------------------
function Test-StartupApproved([string]$Sub, [string]$Name, [string[]]$Hives) {
    foreach ($h in $Hives) {
        $k = "$h\Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\$Sub"
        $v = $null
        try { $v = (Get-Item -LiteralPath $k -ErrorAction Stop).GetValue($Name) } catch { }
        # First byte odd (0x03, 0x01...) = disabled in Task Manager / Settings > Startup
        if ($v -is [byte[]] -and $v.Length -gt 0 -and ($v[0] -band 1)) { return $false }
    }
    $true
}

$script:LauncherExes = @('update.exe', 'rundll32.exe', 'cmd.exe', 'wscript.exe', 'cscript.exe', 'powershell.exe', 'pwsh.exe', 'conhost.exe')

function Get-StartupEntries {
    $script:AppxCache = $null   # packages change (Store updates); re-read them once per run
    $list = New-Object System.Collections.ArrayList

    $runKeys = @(
        @{ Path = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run';             Sub = 'Run';   Hives = @('HKCU:');          Label = 'Run (user)' },
        @{ Path = 'HKLM:\Software\Microsoft\Windows\CurrentVersion\Run';             Sub = 'Run';   Hives = @('HKLM:', 'HKCU:'); Label = 'Run (machine)' },
        @{ Path = 'HKLM:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Run'; Sub = 'Run32'; Hives = @('HKLM:', 'HKCU:'); Label = 'Run (machine, 32-bit)' }
    )
    foreach ($rk in $runKeys) {
        $key = Get-Item -LiteralPath $rk.Path -ErrorAction SilentlyContinue
        if (-not $key) { continue }
        foreach ($vn in $key.GetValueNames()) {
            if (-not $vn) { continue }
            $cmd = Split-CommandLine ([string]$key.GetValue($vn))
            if (-not $cmd) { continue }
            $exeFile = [IO.Path]::GetFileName($cmd.Exe).ToLowerInvariant()
            $matchName = $null
            # Squirrel-style launchers: Update.exe --processStart Discord.exe
            if ($cmd.Arguments -match '--processStart\s+"?([^"\s]+)') { $matchName = [IO.Path]::GetFileNameWithoutExtension($Matches[1]) }
            $name = if ($script:LauncherExes -contains $exeFile) { $vn } else { Get-DisplayName $cmd.Exe $vn }
            [void]$list.Add([pscustomobject]@{
                Name = $name; Exe = $cmd.Exe; Arguments = $cmd.Arguments; LaunchFile = $null; Aumid = $null
                MatchName = $matchName; Enabled = (Test-StartupApproved $rk.Sub $vn $rk.Hives); Location = $rk.Label
            })
        }
    }

    $wsh = New-Object -ComObject WScript.Shell
    $folders = @(
        @{ Dir = [Environment]::GetFolderPath('Startup');       Hives = @('HKCU:');          Label = 'Startup folder (user)' },
        @{ Dir = [Environment]::GetFolderPath('CommonStartup'); Hives = @('HKLM:', 'HKCU:'); Label = 'Startup folder (all users)' }
    )
    foreach ($f in $folders) {
        if (-not $f.Dir -or -not (Test-Path -LiteralPath $f.Dir)) { continue }
        foreach ($file in Get-ChildItem -LiteralPath $f.Dir -File -ErrorAction SilentlyContinue) {
            if ($file.Name -ieq 'desktop.ini') { continue }
            $exe = $file.FullName; $argStr = ''
            if ($file.Extension -ieq '.lnk') {
                try { $sc = $wsh.CreateShortcut($file.FullName); if ($sc.TargetPath) { $exe = $sc.TargetPath; $argStr = $sc.Arguments } } catch { }
            }
            [void]$list.Add([pscustomobject]@{
                Name = $file.BaseName; Exe = $exe; Arguments = $argStr; LaunchFile = $file.FullName; Aumid = $null
                MatchName = $null; Enabled = (Test-StartupApproved 'StartupFolder' $file.Name $f.Hives); Location = $f.Label
            })
        }
    }

    # Packaged apps (Teams, WhatsApp, Phone Link...) register "startup tasks" instead of Run keys.
    $base = 'HKCU:\Software\Classes\Local Settings\Software\Microsoft\Windows\CurrentVersion\AppModel\SystemAppData'
    $tasks = @()
    foreach ($pk in Get-ChildItem -LiteralPath $base -ErrorAction SilentlyContinue) {
        foreach ($tk in Get-ChildItem -LiteralPath $pk.PSPath -ErrorAction SilentlyContinue) {
            $st = $tk.GetValue('State')
            if ($null -ne $st) { $tasks += [pscustomobject]@{ Pfn = $pk.PSChildName; TaskId = $tk.PSChildName; State = [int]$st } }
        }
    }
    foreach ($t in $tasks) {
        $pkg = Get-AppxPackagesCached | Where-Object { $_.PackageFamilyName -eq $t.Pfn } | Select-Object -First 1
        if (-not $pkg) { continue }
        $m = Get-AppxManifest $pkg
        if (-not $m) { continue }
        $node = @($m.SelectNodes("//*[local-name()='StartupTask']")) | Where-Object { $_.GetAttribute('TaskId') -eq $t.TaskId } | Select-Object -First 1
        if (-not $node) { continue }
        $appNode = $node.SelectSingleNode("ancestor::*[local-name()='Application']")
        if (-not $appNode) { continue }
        $rel = $node.ParentNode.GetAttribute('Executable')
        if (-not $rel) { $rel = $appNode.GetAttribute('Executable') }
        $aumid = "$($pkg.PackageFamilyName)!$($appNode.GetAttribute('Id'))"
        $exe = if ($rel) { Join-Path $pkg.InstallLocation ($rel -replace '/', '\') } else { $null }
        $name = Get-StartAppName $aumid
        if (-not $name) { $name = Get-DisplayName $exe $pkg.Name }
        [void]$list.Add([pscustomobject]@{
            Name = $name; Exe = $exe; Arguments = ''; LaunchFile = $null; Aumid = $aumid
            MatchName = $null; Enabled = ($t.State -eq 2 -or $t.State -eq 4); Location = 'Store app startup task'
        })
    }

    # Apps a service starts in your session at sign-in (TeamViewer_Service.exe -> TeamViewer.exe).
    # Task Manager doesn't list these; once you quit one, only a restart brought it back.
    # Matched by name (X_Service.exe -> X.exe), which can't tell whether the service really starts it,
    # so an app only counts as Sure once it has been seen running as the service's child process.
    $known = New-Object 'System.Collections.Generic.HashSet[string]'
    foreach ($e in $list) { if ($e.Exe) { [void]$known.Add($e.Exe.ToLowerInvariant()) } }
    $seen = $null; $procs = $null
    foreach ($svc in Get-CimInstance Win32_Service -Filter "StartMode='Auto' AND State='Running'" -Property Name, DisplayName, PathName, ProcessId -ErrorAction SilentlyContinue) {
        $cmd = Split-CommandLine ([string]$svc.PathName)
        if (-not $cmd -or -not $cmd.Exe -or (Test-UnderWindows $cmd.Exe)) { continue }
        $svcName = [IO.Path]::GetFileNameWithoutExtension($cmd.Exe)
        if ($svcName -notmatch '^(.+?)[ _.-]?(Service|Svc|Daemon)$') { continue }
        $gui = Join-Path (Split-Path -Parent $cmd.Exe) "$($Matches[1]).exe"
        # Skip apps with a startup entry of their own: enabled ones are listed already, disabled ones stay off.
        if ($known.Contains($gui.ToLowerInvariant()) -or -not (Test-GuiExe $gui)) { continue }
        [void]$known.Add($gui.ToLowerInvariant())

        if ($null -eq $seen) {
            $seen = New-Object 'System.Collections.Generic.HashSet[string]'
            try { foreach ($p in @(Get-Content -LiteralPath $script:ServiceAppsPath -Raw -ErrorAction Stop | ConvertFrom-Json)) { if ($p) { [void]$seen.Add([string]$p) } } } catch { }
            $procs = @(Get-CimInstance Win32_Process -Property ParentProcessId, ExecutablePath -ErrorAction SilentlyContinue)
        }
        $k = $gui.ToLowerInvariant()
        if (-not $seen.Contains($k)) {
            $child = $procs | Where-Object { $_.ParentProcessId -eq $svc.ProcessId -and [string]$_.ExecutablePath -ieq $gui } | Select-Object -First 1
            if ($child) {
                [void]$seen.Add($k)
                try {
                    New-Item -ItemType Directory -Force -Path $script:StateDir | Out-Null
                    ConvertTo-Json @($seen) | Set-Content -LiteralPath $script:ServiceAppsPath -Encoding UTF8
                } catch { }
            }
        }
        [void]$list.Add([pscustomobject]@{
            Name = (Get-DisplayName $gui $Matches[1]); Exe = $gui; Arguments = ''; LaunchFile = $null; Aumid = $null
            MatchName = $null; Enabled = $true; Location = "started by service: $($svc.DisplayName)"; Sure = $seen.Contains($k)
        })
    }

    $list.ToArray()
}

# True for a Windows GUI program (PE subsystem 2), false for console tools such as wsl.exe.
function Test-GuiExe([string]$Path) {
    if (-not $Path -or -not [IO.File]::Exists($Path)) { return $false }
    try {
        $fs = [IO.File]::OpenRead($Path)
        try {
            $br = New-Object IO.BinaryReader $fs
            if ($br.ReadUInt16() -ne 0x5A4D) { return $false }        # MZ
            $fs.Position = 0x3C; $pe = $br.ReadInt32()
            $fs.Position = $pe
            if ($br.ReadUInt32() -ne 0x4550) { return $false }        # PE\0\0
            $fs.Position = $pe + 24 + 68                               # optional header -> Subsystem
            return ($br.ReadUInt16() -eq 2)
        } finally { $fs.Dispose() }
    } catch { return $false }
}

# ----------------------------------------------------------------------------------------------
# Close apps: which apps can be closed
# ----------------------------------------------------------------------------------------------
function Get-PrivateMemory {
    $h = @{}
    try {
        foreach ($r in Get-CimInstance Win32_PerfFormattedData_PerfProc_Process -Property IDProcess, WorkingSetPrivate -ErrorAction Stop) {
            $h[[int]$r.IDProcess] = [double]$r.WorkingSetPrivate
        }
    } catch { }
    $h
}

function Get-AppCandidates($Config, $StartupEntries) {
    $sid = (Get-Process -Id $PID).SessionId
    $cim = @(Get-CimInstance Win32_Process -Filter "SessionId=$sid" -Property ProcessId, ParentProcessId, ExecutablePath, CommandLine, Name, CreationDate)
    $gp = @{}; foreach ($p in Get-Process) { $gp[$p.Id] = $p }
    $priv = Get-PrivateMemory
    $wins = [FreeRamNative]::AppWindowCounts()
    $byPid = @{}; foreach ($c in $cim) { $byPid[[int]$c.ProcessId] = $c }

    $parentOf = {
        param($c)
        $pp = $byPid[[int]$c.ParentProcessId]
        if ($pp -and $c.CreationDate -and $pp.CreationDate -and $pp.CreationDate -le $c.CreationDate) { $pp } else { $null }
    }

    # This script and the chain that launched it (e.g. a terminal) are never offered, nor are our children.
    $own = New-Object 'System.Collections.Generic.HashSet[int]'
    $cur = $byPid[$PID]
    $ownExes = New-Object 'System.Collections.Generic.HashSet[string]'
    while ($cur) {
        [void]$own.Add([int]$cur.ProcessId)
        if ($cur.ExecutablePath -and -not (Test-UnderWindows $cur.ExecutablePath)) { [void]$ownExes.Add($cur.ExecutablePath.ToLowerInvariant()) }
        $cur = & $parentOf $cur
    }

    $startupPaths = New-Object 'System.Collections.Generic.HashSet[string]'
    $startupNames = New-Object 'System.Collections.Generic.HashSet[string]'
    foreach ($s in @($StartupEntries) | Where-Object { $_.Enabled -and $_.Sure -ne $false }) {
        if ($s.Exe) { [void]$startupPaths.Add($s.Exe.ToLowerInvariant()) }
        if ($s.MatchName) { [void]$startupNames.Add($s.MatchName.ToLowerInvariant()) }
    }

    $groups = [ordered]@{}
    foreach ($c in $cim) {
        $id = [int]$c.ProcessId
        if ($own.Contains($id)) { continue }
        $exe = $c.ExecutablePath
        if (-not $exe -and $gp.ContainsKey($id)) { try { $exe = $gp[$id].Path } catch { } }
        if (-not $exe -or (Test-UnderWindows $exe)) { continue }
        if ($ownExes.Contains($exe.ToLowerInvariant())) { continue }
        $procName = [IO.Path]::GetFileNameWithoutExtension($exe)
        if (Test-NameMatch $procName $Config.protected) { continue }

        $hasWin = $wins.ContainsKey($id)
        $ancestors = New-Object System.Collections.ArrayList; $ownChild = $false
        $a = & $parentOf $c; $depth = 0
        while ($a -and $depth -lt 32) {
            if ([int]$a.ProcessId -eq $PID) { $ownChild = $true; break }
            [void]$ancestors.Add([IO.Path]::GetFileNameWithoutExtension([string]$a.Name))
            $a = & $parentOf $a; $depth++
        }
        if ($ownChild) { continue }

        $key = $exe.ToLowerInvariant()
        if (-not $groups.Contains($key)) {
            $groups[$key] = [pscustomobject]@{
                Name = $null; BaseName = $null; Exe = $exe; ProcName = $procName; Pids = New-Object System.Collections.ArrayList
                MemoryBytes = 0.0; HasWindow = $false; IsStartup = $false; KeepReason = $null; KeptByParent = $null
                AncestorSets = New-Object System.Collections.ArrayList; Instances = New-Object System.Collections.ArrayList
                Kind = $null; DefaultChecked = $false; Aumid = $null
            }
        }
        $g = $groups[$key]
        [void]$g.Pids.Add($id)
        if ($priv.ContainsKey($id)) { $g.MemoryBytes += $priv[$id] }
        elseif ($gp.ContainsKey($id)) { $g.MemoryBytes += [double]$gp[$id].WorkingSet64 }
        if ($hasWin) { $g.HasWindow = $true }
        # Windowed processes are never kept just because of who started them (e.g. a browser opened from VS Code).
        $set = if ($hasWin) { [string[]]@() } else { [string[]]$ancestors.ToArray() }
        [void]$g.AncestorSets.Add($set)

        # Root process of this app (its parent is not the same exe): remember how to relaunch it.
        $parent = & $parentOf $c
        $parentExe = if ($parent) { [string]$parent.ExecutablePath } else { $null }
        if (-not $parentExe -or $parentExe.ToLowerInvariant() -ne $key) {
            # Skip helpers spawned by another app (e.g. WebView2 under Teams) - their parent brings them back.
            $relaunch = $hasWin -or -not $parent -or -not $parentExe -or (Test-UnderWindows $parentExe)
            if ($relaunch) {
                $argStr = ''
                if ($c.CommandLine) { $sp = Split-CommandLine $c.CommandLine; if ($sp) { $argStr = $sp.Arguments } }
                if (-not ($g.Instances | Where-Object { $_.Arguments -eq $argStr })) {
                    [void]$g.Instances.Add([pscustomobject]@{ Arguments = $argStr; HadWindow = $hasWin })
                }
            }
        }
    }

    $result = foreach ($g in $groups.Values) {
        $g.BaseName = Get-DisplayName $g.Exe $g.ProcName
        $g.Name = if ($g.Pids.Count -gt 1) { "$($g.BaseName) ($($g.Pids.Count))" } else { $g.BaseName }
        $g.IsStartup = $startupPaths.Contains($g.Exe.ToLowerInvariant()) -or $startupNames.Contains($g.ProcName.ToLowerInvariant())
        Update-GroupKeep $g $Config.keep
        $g.DefaultChecked = (-not $g.KeepReason) -and ($g.HasWindow -or $g.IsStartup)
        $g
    }
    @($result | Sort-Object -Property @{ Expression = 'MemoryBytes'; Descending = $true })
}

# Recompute whether an app is kept (and its "Kind" text) against the current keep list.
function Update-GroupKeep($Group, $Keep) {
    $Group.KeepReason = $null; $Group.KeptByParent = $null
    if ((Test-NameMatch $Group.ProcName $Keep) -or (Test-NameMatch $Group.BaseName $Keep)) {
        $Group.KeepReason = 'in keep list'
    } else {
        # Kept if every one of its processes was started (directly or not) by a kept app.
        $by = $null; $all = $Group.AncestorSets.Count -gt 0
        foreach ($set in $Group.AncestorSets) {
            $hit = @($set | Where-Object { Test-NameMatch $_ $Keep } | Select-Object -First 1)
            if ($hit.Count -eq 0) { $all = $false; break }
            if (-not $by) { $by = $hit[0] }
        }
        if ($all -and $by) { $Group.KeepReason = "started by $by"; $Group.KeptByParent = $by }
    }
    $kind = if ($Group.HasWindow) { 'Open window' } else { 'Background' }
    if ($Group.IsStartup) { $kind += ' · startup app' }
    if ($Group.KeepReason) { $kind += " · kept ($($Group.KeepReason))" }
    $Group.Kind = $kind
}

# Write the keep list back to config.json (other settings and the _help notes are preserved).
function Save-KeepList([string[]]$Keep) {
    $Keep = @($Keep | Where-Object { $_ -and $_.Trim() } | ForEach-Object { $_.Trim() } | Sort-Object -Unique)
    $obj = $null
    if (Test-Path -LiteralPath $script:ConfigPath) {
        try { $obj = Get-Content -LiteralPath $script:ConfigPath -Raw | ConvertFrom-Json } catch { }
    }
    if (-not $obj) { $obj = [pscustomobject]$script:DefaultConfig }
    if ($obj.PSObject.Properties['keep']) { $obj.keep = $Keep } else { $obj | Add-Member -NotePropertyName keep -NotePropertyValue $Keep }

    # Small formatter: one line per setting, arrays wrapped - far more readable than PS 5.1's ConvertTo-Json.
    $lines = @()
    foreach ($p in $obj.PSObject.Properties) {
        $k = ConvertTo-Json $p.Name -Compress
        if ($p.Value -is [array]) {
            $vals = @($p.Value | ForEach-Object { ConvertTo-Json ([string]$_) -Compress })
            $rows = @(); $row = ''
            foreach ($v in $vals) {
                if ($row -and ($row.Length + $v.Length) -gt 100) { $rows += $row.TrimEnd(); $row = '' }
                $row += "$v, "
            }
            if ($row) { $rows += $row.TrimEnd() }
            $body = ($rows -join "`r`n    ").TrimEnd(',')
            $lines += if ($vals.Count) { "  ${k}: [`r`n    $body`r`n  ]" } else { "  ${k}: []" }
        } else {
            $lines += "  ${k}: $(ConvertTo-Json $p.Value -Compress)"
        }
    }
    $json = "{`r`n" + ($lines -join ",`r`n") + "`r`n}`r`n"
    $json = [regex]::Replace($json, '\\u00(27|3c|3e|26)', { param($m) [string][char][Convert]::ToInt32($m.Groups[1].Value, 16) })
    $json | Set-Content -LiteralPath $script:ConfigPath -Encoding UTF8 -NoNewline
    if ($script:Config) { $script:Config.keep = $Keep }
}

# Close the selected app groups. Returns what was closed, what was left, and relaunch records.
function Invoke-CloseApps($Groups, $Config, [scriptblock]$OnProgress) {
    $timeout = [double]$Config.gracefulTimeoutSeconds
    $memBefore = (Get-MemoryStatus).Available
    $work = @()
    # Resolve relaunch AUMIDs before closing anything: closing a Store app can install its update.
    foreach ($g in $Groups) {
        if ($g.Exe -match '\\WindowsApps\\' -and -not $g.Aumid) { $g.Aumid = Get-AumidForExe $g.Exe }
    }
    foreach ($g in $Groups) {
        $pids = [int[]]@($g.Pids)
        $sent = 0
        if ($g.HasWindow) { $sent = [FreeRamNative]::CloseAppWindows($pids) }
        if ($sent -eq 0) { Stop-Process -Id $pids -Force -ErrorAction SilentlyContinue }   # tray/background app: nothing to ask
        $work += [pscustomobject]@{ Group = $g; Pids = $pids; Graceful = ($sent -gt 0); Done = $false }
    }

    $deadline = (Get-Date).AddSeconds($timeout)
    while ((Get-Date) -lt $deadline) {
        $open = @($work | Where-Object { -not $_.Done })
        foreach ($w in $open) { if (-not (Get-Process -Id $w.Pids -ErrorAction SilentlyContinue)) { $w.Done = $true } }
        $open = @($work | Where-Object { -not $_.Done })
        if ($open.Count -eq 0) { break }
        if ($OnProgress) { & $OnProgress ("Waiting for {0} app(s) to close… {1}" -f $open.Count, (($open | ForEach-Object { $_.Group.Name }) -join ', ')) }
        [Windows.Forms.Application]::DoEvents()
        Start-Sleep -Milliseconds 250
    }

    # Still running: if it has no window left (closed to tray), force it. If a window is still open,
    # it is probably asking to save something - ask the user before forcing.
    $wins = [FreeRamNative]::AppWindowCounts()
    $toForce = @(); $askAbout = @()
    foreach ($w in @($work | Where-Object { -not $_.Done })) {
        $alive = @(Get-Process -Id $w.Pids -ErrorAction SilentlyContinue)
        if ($alive.Count -eq 0) { $w.Done = $true; continue }
        if (@($alive | Where-Object { $wins.ContainsKey($_.Id) }).Count -gt 0) { $askAbout += $w } else { $toForce += $w }
    }
    $skipped = @()
    if ($askAbout.Count -gt 0) {
        $force = -not $Config.askBeforeForceClose
        if (-not $force) {
            $names = ($askAbout | ForEach-Object { " • $($_.Group.Name)" }) -join "`n"
            $ans = [Windows.Forms.MessageBox]::Show(
                "These apps still have a window open - they may be asking you to save something:`n`n$names`n`nForce close them anyway? Unsaved work will be lost.`n`nYes = force close    No = leave them running",
                $script:AppName, 'YesNo', 'Warning', 'Button2')
            $force = ($ans -eq 'Yes')
        }
        if ($force) { $toForce += $askAbout } else { $skipped += $askAbout }
    }
    foreach ($w in $toForce) { Stop-Process -Id $w.Pids -Force -ErrorAction SilentlyContinue }
    if ($toForce.Count -gt 0) { Start-Sleep -Milliseconds 800 }
    $failed = @()
    foreach ($w in $toForce) {
        if (Get-Process -Id $w.Pids -ErrorAction SilentlyContinue) { $failed += $w } else { $w.Done = $true }
    }

    Start-Sleep -Milliseconds 700
    $memAfter = (Get-MemoryStatus).Available

    $records = @()
    $closed = @($work | Where-Object { $_.Done })
    foreach ($w in $closed) {
        foreach ($inst in $w.Group.Instances) {
            $records += [pscustomobject]@{
                Name = $w.Group.BaseName; Exe = $w.Group.Exe; Arguments = $inst.Arguments
                Aumid = $w.Group.Aumid; HadWindow = [bool]$inst.HadWindow
            }
        }
    }
    [pscustomobject]@{
        Closed     = $closed
        Skipped    = $skipped
        Failed     = $failed
        Records    = $records
        FreedBytes = [Math]::Max(0, $memAfter - $memBefore)
    }
}

# ----------------------------------------------------------------------------------------------
# Relaunch apps: which apps to launch again
# ----------------------------------------------------------------------------------------------
# Interpreters run a script named in their arguments. A running interpreter only counts as the
# app if it runs the same script (otherwise any pythonw.exe would hide a closed python startup app).
$script:InterpreterExes = @('python*', 'pythonw*', 'py', 'pyw', 'node', 'wscript', 'cscript', 'cmd', 'powershell',
                            'pwsh', 'AutoHotkey*', 'java', 'javaw', 'mshta', 'Rscript')

function Get-ScriptArgument([string]$Arguments) {
    foreach ($m in [regex]::Matches([string]$Arguments, '"([^"]+)"|(\S+)')) {
        $t = if ($m.Groups[1].Success) { $m.Groups[1].Value } else { $m.Groups[2].Value }
        if ($t -match '^[-/]') { continue }
        $ext = $null
        try { $ext = [IO.Path]::GetExtension($t) } catch { }
        if ($ext) { return $t }
    }
    $null
}

function Get-RelaunchItems($State, $StartupEntries) {
    $runPaths = New-Object 'System.Collections.Generic.HashSet[string]'
    $runNames = New-Object 'System.Collections.Generic.HashSet[string]'
    $cmdLines = New-Object 'System.Collections.Generic.List[string]'
    foreach ($c in Get-CimInstance Win32_Process -Property ProcessId, Name, ExecutablePath, CommandLine) {
        if ($c.ExecutablePath) { [void]$runPaths.Add($c.ExecutablePath.ToLowerInvariant()) }
        if ($c.Name) { [void]$runNames.Add([IO.Path]::GetFileNameWithoutExtension($c.Name).ToLowerInvariant()) }
        if ($c.CommandLine -and $c.ProcessId -ne $PID) { $cmdLines.Add($c.CommandLine) }
    }
    $cmdHas = {
        param([string]$Text)
        foreach ($l in $cmdLines) { if ($l.IndexOf($Text, [StringComparison]::OrdinalIgnoreCase) -ge 0) { return $true } }
        $false
    }
    $isRunning = {
        param([string]$Exe, [string]$Arguments, [string]$MatchName)
        if ($MatchName) { return $runNames.Contains($MatchName.ToLowerInvariant()) }
        if (-not $Exe) { return $false }
        $ext = $null
        try { $ext = [IO.Path]::GetExtension($Exe) } catch { }
        # A script or document (.ahk, .cmd, .py...): look for it in an interpreter's command line.
        if ($ext -and $ext -ine '.exe') { return (& $cmdHas ([IO.Path]::GetFileName($Exe))) }
        if (Test-NameMatch ([IO.Path]::GetFileNameWithoutExtension($Exe)) $script:InterpreterExes) {
            $scr = Get-ScriptArgument $Arguments
            if ($scr) { return (& $cmdHas ([IO.Path]::GetFileName($scr))) }
        }
        # Browser web apps (Telegram Web...) run inside the browser, identified by --app-id.
        if ($Arguments -match '--app-id=([a-z]+)') { return (& $cmdHas "--app-id=$($Matches[1])") }
        $runPaths.Contains($Exe.ToLowerInvariant())
    }

    $items = New-Object System.Collections.ArrayList
    foreach ($r in @($State.closed)) {
        if (-not $r -or -not $r.Exe) { continue }
        if (& $isRunning $r.Exe ([string]$r.Arguments) $null) { continue }
        [void]$items.Add([pscustomobject]@{
            Name = $r.Name; Exe = $r.Exe; Arguments = [string]$r.Arguments; Aumid = $r.Aumid; LaunchFile = $null
            HadWindow = [bool]$r.HadWindow; Source = 'Closed by Free RAM Manager'; Record = $r; Launched = $false; Checked = $true
        })
    }
    foreach ($s in @($StartupEntries) | Where-Object { $_.Enabled }) {
        if ($s.Exe -and (Test-UnderWindows $s.Exe)) { continue }          # Windows' own entries - never closed by us
        if (-not $s.Aumid -and -not $s.LaunchFile -and -not ($s.Exe -and [IO.File]::Exists($s.Exe))) { continue }
        if (& $isRunning $s.Exe $s.Arguments $s.MatchName) { continue }
        $same = @($items | Where-Object {
            ($s.Exe -and $_.Exe -ieq $s.Exe) -or
            ($s.MatchName -and [IO.Path]::GetFileNameWithoutExtension($_.Exe) -ieq $s.MatchName) -or
            ($s.Aumid -and $_.Aumid -eq $s.Aumid)
        })
        if ($same.Count -gt 0) {
            foreach ($i in $same) {
                $i.Source = 'Closed by Free RAM Manager · startup app'
                # It was only running in the background: start it the way Windows does at sign-in.
                if (-not $i.HadWindow) { $i.Exe = $s.Exe; $i.Arguments = $s.Arguments; $i.LaunchFile = $s.LaunchFile; $i.Aumid = $s.Aumid }
            }
            continue
        }
        [void]$items.Add([pscustomobject]@{
            Name = $s.Name; Exe = $s.Exe; Arguments = $s.Arguments; Aumid = $s.Aumid; LaunchFile = $s.LaunchFile
            HadWindow = $false; Source = "Startup app ($($s.Location))"; Record = $null; Launched = $false
            # Not yet seen being started by its service: offered, but you decide.
            Checked = ($s.Sure -ne $false)
        })
    }
    $items.ToArray()
}

function Get-LaunchText($Item) {
    if ($Item.Aumid) { return "shell:AppsFolder\$($Item.Aumid)" }
    if ($Item.LaunchFile) { return $Item.LaunchFile }
    if ($Item.Arguments) { return "`"$($Item.Exe)`" $($Item.Arguments)" }
    $Item.Exe
}

function Invoke-Launch($Items, [scriptblock]$OnProgress) {
    $ok = 0; $failed = @()
    foreach ($it in $Items) {
        if ($OnProgress) { & $OnProgress "Launching $($it.Name)…" }
        [Windows.Forms.Application]::DoEvents()
        try {
            if ($it.Aumid) {
                Start-Process -FilePath 'explorer.exe' -ArgumentList "shell:AppsFolder\$($it.Aumid)" -ErrorAction Stop
            } elseif ($it.LaunchFile) {
                Start-Process -FilePath $it.LaunchFile -ErrorAction Stop
            } else {
                $sp = @{ FilePath = $it.Exe; ErrorAction = 'Stop' }
                $wd = Split-Path -Parent $it.Exe
                if ($wd -and (Test-Path -LiteralPath $wd)) { $sp.WorkingDirectory = $wd }
                if ($it.Arguments) { $sp.ArgumentList = $it.Arguments }
                Start-Process @sp
            }
            $it.Launched = $true
            $ok++
            Start-Sleep -Milliseconds 300
        } catch {
            $failed += "$($it.Name): $($_.Exception.Message)"
        }
    }
    [pscustomobject]@{ Launched = $ok; Failed = $failed }
}

# ----------------------------------------------------------------------------------------------
# -List: console preview, no changes
# ----------------------------------------------------------------------------------------------
if ($List) {
    $cfg = Get-Config
    $state = Get-State
    $startup = Get-StartupEntries
    Write-Host "`nFree RAM Manager remembers $(@($state.closed | Where-Object { $_ }).Count) closed app(s)" -ForegroundColor Cyan
    Write-Host "`n=== Close apps would offer ([x] = checked by default) ===" -ForegroundColor Cyan
    Get-AppCandidates $cfg $startup | ForEach-Object {
        [pscustomobject]@{ Sel = $(if ($_.DefaultChecked) { '[x]' } else { '[ ]' }); App = $_.Name; Memory = (Format-Bytes $_.MemoryBytes); Kind = $_.Kind }
    } | Format-Table -AutoSize | Out-String -Width 200 | Write-Host
    Write-Host "=== Startup entries found ===" -ForegroundColor Cyan
    $startup | ForEach-Object {
        [pscustomobject]@{ Enabled = $_.Enabled; Name = $_.Name; Where = $_.Location; Command = (Get-LaunchText $_) }
    } | Format-Table -AutoSize | Out-String -Width 220 | Write-Host
    Write-Host "=== Relaunch apps would offer ===" -ForegroundColor Cyan
    Get-RelaunchItems $state $startup | ForEach-Object {
        [pscustomobject]@{ Sel = $(if ($_.Checked) { '[x]' } else { '[ ]' }); App = $_.Name; Source = $_.Source; Command = (Get-LaunchText $_) }
    } | Format-Table -AutoSize | Out-String -Width 220 | Write-Host
    return
}

# ----------------------------------------------------------------------------------------------
# GUI
# ----------------------------------------------------------------------------------------------
$hwnd = [FreeRamNative]::GetConsoleWindow()
if ($hwnd -ne [IntPtr]::Zero) { [void][FreeRamNative]::ShowWindow($hwnd, 0) }
[void][FreeRamNative]::SetProcessDPIAware()
[Windows.Forms.Application]::EnableVisualStyles()

$g0 = [Drawing.Graphics]::FromHwnd([IntPtr]::Zero)
$script:Scale = $g0.DpiX / 96.0
$g0.Dispose()
function S([double]$v) { [int][Math]::Round($v * $script:Scale) }

$script:ColOn     = [Drawing.Color]::FromArgb(22, 163, 74)
$script:ColOff    = [Drawing.Color]::FromArgb(100, 116, 139)
$script:ColText   = [Drawing.Color]::FromArgb(15, 23, 42)
$script:ColMuted  = [Drawing.Color]::FromArgb(100, 116, 139)
$script:ColTrack  = [Drawing.Color]::FromArgb(226, 232, 240)
$script:ColBg     = [Drawing.Color]::White
$script:FontBase  = New-Object Drawing.Font('Segoe UI', 9.5)
$script:FontSmall = New-Object Drawing.Font('Segoe UI', 8.75)
$script:FontTitle = New-Object Drawing.Font('Segoe UI Semibold', 17)
$script:FontState = New-Object Drawing.Font('Segoe UI Semibold', 12)
$script:FontBtn   = New-Object Drawing.Font('Segoe UI Semibold', 11)

function New-ModeIcon([bool]$On) {
    $bmp = New-Object Drawing.Bitmap 64, 64
    $gr = [Drawing.Graphics]::FromImage($bmp)
    $gr.SmoothingMode = 'AntiAlias'
    $col = if ($On) { $script:ColOn } else { $script:ColOff }
    $gr.FillEllipse((New-Object Drawing.SolidBrush $col), 2, 2, 60, 60)
    $bolt = [Drawing.Point[]]@(
        (New-Object Drawing.Point 36, 8), (New-Object Drawing.Point 16, 36), (New-Object Drawing.Point 30, 36),
        (New-Object Drawing.Point 26, 56), (New-Object Drawing.Point 48, 26), (New-Object Drawing.Point 34, 26))
    $gr.FillPolygon([Drawing.Brushes]::White, $bolt)
    $gr.Dispose()
    [Drawing.Icon]::FromHandle($bmp.GetHicon())
}
$script:IconOn  = New-ModeIcon $true
$script:IconOff = New-ModeIcon $false

function New-Label([string]$Text, $X, $Y, $W, $H, $Font, $Color) {
    $l = New-Object Windows.Forms.Label
    $l.Text = $Text; $l.Location = New-Object Drawing.Point((S $X), (S $Y)); $l.Size = New-Object Drawing.Size((S $W), (S $H))
    $l.Font = $Font; $l.ForeColor = $Color; $l.BackColor = [Drawing.Color]::Transparent
    $l
}

function New-Button([string]$Text, $X, $Y, $W, $H) {
    $b = New-Object Windows.Forms.Button
    $b.Text = $Text; $b.Location = New-Object Drawing.Point((S $X), (S $Y)); $b.Size = New-Object Drawing.Size((S $W), (S $H))
    $b.Font = $script:FontBase
    $b
}

# Checklist dialog used for both directions. Returns $null on cancel, else @{ Items = selected }.
function Show-Picker {
    param(
        $Owner, [string]$Title, [string]$Heading, [string]$Intro, [object[]]$Columns, [object[]]$Items,
        [scriptblock]$Row, [scriptblock]$IsChecked, [string]$ConfirmText, [string]$EmptyText, [switch]$ShowMemory,
        [switch]$KeepActions
    )
    $f = New-Object Windows.Forms.Form
    $f.Text = $Title; $f.Icon = $Owner.Icon; $f.Font = $script:FontBase; $f.BackColor = $script:ColBg
    $f.StartPosition = 'CenterParent'; $f.MinimizeBox = $false; $f.ShowInTaskbar = $false
    $f.ClientSize = New-Object Drawing.Size((S 760), (S 500))
    $f.MinimumSize = New-Object Drawing.Size((S 560), (S 360))

    $h = New-Label $Heading 18 14 720 30 $script:FontState $script:ColText
    $h.Anchor = 'Top, Left, Right'
    $i = New-Label $Intro 18 44 724 40 $script:FontBase $script:ColMuted
    $i.Anchor = 'Top, Left, Right'

    $lv = New-Object Windows.Forms.ListView
    $lv.View = 'Details'; $lv.CheckBoxes = $true; $lv.FullRowSelect = $true; $lv.HeaderStyle = 'Nonclickable'
    $lv.Location = New-Object Drawing.Point((S 18), (S 90))
    $lv.Size = New-Object Drawing.Size((S 724), (S 340))
    $lv.Anchor = 'Top, Bottom, Left, Right'
    foreach ($c in $Columns) {
        $align = if ($c.Right) { 'Right' } else { 'Left' }
        [void]$lv.Columns.Add($c.Text, (S $c.Width), $align)
    }
    $renderRow = {
        param($li)
        $cells = @(& $Row $li.Tag)
        $li.Text = [string]$cells[0]
        for ($ci = 1; $ci -lt $cells.Count; $ci++) {
            if ($li.SubItems.Count -le $ci) { [void]$li.SubItems.Add([string]$cells[$ci]) } else { $li.SubItems[$ci].Text = [string]$cells[$ci] }
        }
        $li.ForeColor = if ($KeepActions -and $li.Tag.KeepReason) { $script:ColMuted } else { $script:ColText }
    }
    foreach ($it in @($Items)) {
        $li = New-Object Windows.Forms.ListViewItem('')
        $li.Tag = $it
        & $renderRow $li
        $li.Checked = [bool](& $IsChecked $it)
        [void]$lv.Items.Add($li)
    }

    $empty = New-Label $EmptyText 30 130 700 40 $script:FontBase $script:ColMuted
    $empty.BackColor = [Drawing.Color]::White
    $empty.Visible = ($lv.Items.Count -eq 0)

    $sum = New-Label '' 18 442 290 22 $script:FontBase $script:ColText
    $sum.Anchor = 'Bottom, Left'
    $all = New-Object Windows.Forms.LinkLabel
    $all.Text = 'Select all'; $all.AutoSize = $true; $all.Location = New-Object Drawing.Point((S 18), (S 468)); $all.Anchor = 'Bottom, Left'
    $none = New-Object Windows.Forms.LinkLabel
    $none.Text = 'Select none'; $none.AutoSize = $true; $none.Location = New-Object Drawing.Point((S 96), (S 468)); $none.Anchor = 'Bottom, Left'

    $ok = New-Button $ConfirmText 498 452 150 34
    $ok.Anchor = 'Bottom, Right'; $ok.DialogResult = 'OK'
    $ok.FlatStyle = 'Flat'; $ok.BackColor = $script:ColOn; $ok.ForeColor = [Drawing.Color]::White; $ok.FlatAppearance.BorderSize = 0
    $ok.Font = New-Object Drawing.Font('Segoe UI Semibold', 9.5)
    $cancel = New-Button 'Cancel' 656 452 86 34
    $cancel.Anchor = 'Bottom, Right'; $cancel.DialogResult = 'Cancel'
    $f.CancelButton = $cancel

    $updateSum = {
        $n = $lv.CheckedItems.Count
        $txt = "$n of $($lv.Items.Count) selected"
        if ($ShowMemory) {
            $mem = 0.0; foreach ($ci in $lv.CheckedItems) { $mem += [double]$ci.Tag.MemoryBytes }
            $txt += "  ·  about $(Format-Bytes $mem) to free"
        }
        $sum.Text = $txt
    }
    & $updateSum
    $lv.add_ItemChecked({ & $updateSum })
    $all.add_LinkClicked({ foreach ($x in $lv.Items) { $x.Checked = $true } })
    $none.add_LinkClicked({ foreach ($x in $lv.Items) { $x.Checked = $false } })

    $f.Controls.AddRange(@($h, $i, $empty, $lv, $sum, $all, $none, $ok, $cancel))

    if ($KeepActions) {
        $keepBtn = New-Button 'Always keep' 318 452 170 34
        $keepBtn.Anchor = 'Bottom, Right'; $keepBtn.Enabled = $false
        $tip = New-Object Windows.Forms.ToolTip
        $tip.SetToolTip($keepBtn, 'Add the selected app(s) to your keep list, so they are never ticked for closing. Saved for next time.')

        $selGroups = { @(foreach ($x in $lv.SelectedItems) { $x.Tag }) }
        $updateKeepBtn = {
            $sel = @(& $selGroups)
            $keepBtn.Enabled = $sel.Count -gt 0
            $allKept = $sel.Count -gt 0 -and @($sel | Where-Object { -not $_.KeepReason }).Count -eq 0
            $keepBtn.Text = if ($allKept) { 'Stop keeping' } else { 'Always keep' }
        }
        $reevaluate = {
            foreach ($x in $lv.Items) {
                $was = [bool]$x.Tag.KeepReason
                Update-GroupKeep $x.Tag $script:Config.keep
                $now = [bool]$x.Tag.KeepReason
                & $renderRow $x
                if ($was -ne $now) { $x.Checked = (-not $now) -and ($x.Tag.HasWindow -or $x.Tag.IsStartup) }
            }
            & $updateKeepBtn
            & $updateSum
        }
        $toggleKeep = {
            $sel = @(& $selGroups)
            if ($sel.Count -eq 0) { return }
            $keep = [Collections.ArrayList]@($script:Config.keep)
            if ($keepBtn.Text -eq 'Always keep') {
                foreach ($g in $sel) { if (-not $g.KeepReason -and -not ($keep -contains $g.ProcName)) { [void]$keep.Add($g.ProcName) } }
            } else {
                # Remove every keep entry that makes these apps kept (their own entry, or the app that started them).
                $remove = @()
                foreach ($g in $sel) {
                    $names = if ($g.KeptByParent) { @($g.KeptByParent) } else { @($g.ProcName, $g.BaseName) }
                    foreach ($p in $keep) { foreach ($n in $names) { if ($n -and $n -like $p -and $remove -notcontains $p) { $remove += $p } } }
                }
                if ($remove.Count -eq 0) { return }
                $broad = @($remove | Where-Object { $_ -match '[\*\?\[]' }) + @($sel | Where-Object { $_.KeptByParent } | ForEach-Object { $_.KeptByParent })
                if ($broad.Count -gt 0) {
                    $msg = "This removes these entries from the keep list:`n`n" + (($remove | ForEach-Object { " • $_" }) -join "`n") +
                           "`n`nThey may also cover other apps (for example the app that started this one). Continue?"
                    if ([Windows.Forms.MessageBox]::Show($msg, $script:AppName, 'YesNo', 'Question') -ne 'Yes') { return }
                }
                foreach ($p in $remove) { $keep.Remove($p) }
            }
            Save-KeepList ([string[]]$keep.ToArray())
            & $reevaluate
        }

        $safeToggle = {
            try { & $toggleKeep }
            catch { [void][Windows.Forms.MessageBox]::Show("Couldn't update the keep list:`n`n$($_.Exception.Message)", $script:AppName, 'OK', 'Error') }
        }
        $keepBtn.add_Click({ & $safeToggle })
        $lv.add_SelectedIndexChanged({ & $updateKeepBtn })

        $menu = New-Object Windows.Forms.ContextMenuStrip
        $menuItem = $menu.Items.Add('Always keep')
        $menu.add_Opening({ param($s, $e) & $updateKeepBtn; $menuItem.Text = $keepBtn.Text; if (-not $keepBtn.Enabled) { $e.Cancel = $true } })
        $menuItem.add_Click({ & $safeToggle })
        $lv.ContextMenuStrip = $menu

        $f.Controls.Add($keepBtn)
    }
    $empty.BringToFront()
    $res = $f.ShowDialog($Owner)
    $selected = @(foreach ($ci in $lv.CheckedItems) { $ci.Tag })
    $f.Dispose()
    if ($res -ne 'OK') { return $null }
    [pscustomobject]@{ Items = $selected }
}

# Add / remove keep-list entries. Saves to config.json on "Save".
function Show-KeepEditor($Owner) {
    $script:Config = Get-Config
    $f = New-Object Windows.Forms.Form
    $f.Text = 'Keep list'; $f.Icon = $Owner.Icon; $f.Font = $script:FontBase; $f.BackColor = $script:ColBg
    $f.FormBorderStyle = 'FixedDialog'; $f.MaximizeBox = $false; $f.MinimizeBox = $false; $f.ShowInTaskbar = $false
    $f.StartPosition = 'CenterParent'
    $f.ClientSize = New-Object Drawing.Size((S 420), (S 470))

    $h = New-Label 'Apps to keep running' 18 14 380 28 $script:FontState $script:ColText
    $i = New-Label 'These are never ticked in Close apps (you can still tick them yourself), nor are background processes they start. Use a process or app name; * is a wildcard, e.g. python*.' 18 44 386 58 $script:FontSmall $script:ColMuted

    $lb = New-Object Windows.Forms.ListBox
    $lb.Location = New-Object Drawing.Point((S 18), (S 106)); $lb.Size = New-Object Drawing.Size((S 290), (S 270))
    $lb.SelectionMode = 'MultiExtended'; $lb.Sorted = $true; $lb.IntegralHeight = $false
    foreach ($k in @($script:Config.keep)) { if ($k) { [void]$lb.Items.Add([string]$k) } }

    $remove = New-Button 'Remove' 318 106 86 30
    $remove.Enabled = $false

    $tb = New-Object Windows.Forms.TextBox
    $tb.Location = New-Object Drawing.Point((S 18), (S 388)); $tb.Size = New-Object Drawing.Size((S 290), (S 26))
    # Suggest names of running apps while typing.
    $names = New-Object Windows.Forms.AutoCompleteStringCollection
    foreach ($n in (Get-Process | Select-Object -ExpandProperty ProcessName -Unique)) { [void]$names.Add($n) }
    $tb.AutoCompleteCustomSource = $names; $tb.AutoCompleteSource = 'CustomSource'; $tb.AutoCompleteMode = 'SuggestAppend'
    $add = New-Button 'Add' 318 386 86 30
    $add.Enabled = $false

    $save = New-Button 'Save' 222 428 90 32
    $save.DialogResult = 'OK'
    $save.FlatStyle = 'Flat'; $save.BackColor = $script:ColOn; $save.ForeColor = [Drawing.Color]::White; $save.FlatAppearance.BorderSize = 0
    $cancel = New-Button 'Cancel' 318 428 86 32
    $cancel.DialogResult = 'Cancel'
    $f.CancelButton = $cancel

    $doAdd = {
        $v = $tb.Text.Trim() -replace '\.exe$', ''
        if (-not $v) { return }
        $exists = $false; foreach ($x in $lb.Items) { if ($x -ieq $v) { $exists = $true } }
        if (-not $exists) { [void]$lb.Items.Add($v) }
        $lb.ClearSelected(); $lb.SelectedItem = ($lb.Items | Where-Object { $_ -ieq $v } | Select-Object -First 1)
        $tb.Clear(); $tb.Focus()
    }
    $doRemove = { foreach ($x in @($lb.SelectedItems)) { $lb.Items.Remove($x) } }

    $tb.add_TextChanged({ $add.Enabled = [bool]$tb.Text.Trim() })
    $tb.add_KeyDown({ param($s, $e) if ($e.KeyCode -eq 'Enter') { $e.SuppressKeyPress = $true; & $doAdd } })
    $add.add_Click({ & $doAdd })
    $lb.add_SelectedIndexChanged({ $remove.Enabled = $lb.SelectedItems.Count -gt 0 })
    $lb.add_KeyDown({ param($s, $e) if ($e.KeyCode -eq 'Delete') { & $doRemove } })
    $remove.add_Click({ & $doRemove })

    $f.Controls.AddRange(@($h, $i, $lb, $remove, $tb, $add, $save, $cancel))
    $f.add_Shown({ $tb.Focus() })
    if ($f.ShowDialog($Owner) -eq 'OK') {
        try { Save-KeepList ([string[]]@($lb.Items)) }
        catch { [void][Windows.Forms.MessageBox]::Show("Couldn't save the keep list:`n`n$($_.Exception.Message)", $script:AppName, 'OK', 'Error') }
    }
    $f.Dispose()
}

function Show-MainWindow {
    $script:Config = Get-Config
    $script:State = Get-State

    $form = New-Object Windows.Forms.Form
    $form.Text = $script:AppName; $form.Font = $script:FontBase; $form.BackColor = $script:ColBg
    $form.FormBorderStyle = 'FixedSingle'; $form.MaximizeBox = $false; $form.StartPosition = 'CenterScreen'
    $form.ClientSize = New-Object Drawing.Size((S 440), (S 312))

    $title = New-Label $script:AppName 20 14 400 40 $script:FontTitle $script:ColText
    $sub = New-Label 'Close what you don''t need. Give the memory to your model.' 22 54 400 20 $script:FontBase $script:ColMuted
    $dot = New-Label '●' 18 88 26 30 $script:FontState $script:ColOff
    $state = New-Label '' 42 89 380 26 $script:FontState $script:ColText
    $detail = New-Label '' 43 115 380 36 $script:FontSmall $script:ColMuted
    $memLbl = New-Label '' 20 158 400 20 $script:FontBase $script:ColText

    $bar = New-Object Windows.Forms.Panel
    $bar.Location = New-Object Drawing.Point((S 20), (S 182)); $bar.Size = New-Object Drawing.Size((S 400), (S 10))
    $script:MemRatio = 0.0
    $bar.add_Paint({
        param($s, $e)
        $e.Graphics.Clear($script:ColTrack)
        $col = if ($script:MemRatio -gt 0.85) { [Drawing.Color]::FromArgb(220, 38, 38) } elseif ($script:MemRatio -gt 0.7) { [Drawing.Color]::FromArgb(217, 119, 6) } else { $script:ColOn }
        $w = [int]($s.Width * $script:MemRatio)
        if ($w -gt 0) { $e.Graphics.FillRectangle((New-Object Drawing.SolidBrush $col), 0, 0, $w, $s.Height) }
    })

    # Two actions, always available: close apps to free memory, relaunch what's missing.
    $newActionButton = {
        param([string]$Text, $X, $Back, [string]$Tip)
        $b = New-Object Windows.Forms.Button
        $b.Location = New-Object Drawing.Point((S $X), (S 208)); $b.Size = New-Object Drawing.Size((S 195), (S 50))
        $b.FlatStyle = 'Flat'; $b.FlatAppearance.BorderSize = 0; $b.ForeColor = [Drawing.Color]::White
        $b.BackColor = $Back; $b.Font = $script:FontBtn; $b.Cursor = 'Hand'; $b.Text = $Text
        (New-Object Windows.Forms.ToolTip).SetToolTip($b, $Tip)
        $b
    }
    $btnClose = & $newActionButton 'Close apps…' 20 $script:ColOn 'Pick running apps to close and free their memory. Free RAM Manager remembers them for Relaunch.'
    $btnRelaunch = & $newActionButton 'Relaunch apps…' 225 ([Drawing.Color]::FromArgb(51, 65, 85)) 'Start the apps Free RAM Manager closed, plus enabled startup apps that aren''t running - no restart needed.'
    $keepLink = New-Object Windows.Forms.LinkLabel
    $keepLink.Text = 'Keep list…'; $keepLink.AutoSize = $true
    $keepLink.Location = New-Object Drawing.Point((S 20), (S 276))
    $keepLink.add_LinkClicked({
        try { Show-KeepEditor $form }
        catch { [void][Windows.Forms.MessageBox]::Show("Something went wrong:`n`n$($_.Exception.Message)", $script:AppName, 'OK', 'Error') }
    })

    $settings = New-Object Windows.Forms.LinkLabel
    $settings.Text = 'Other settings (config.json)'; $settings.AutoSize = $true
    $settings.Location = New-Object Drawing.Point((S 110), (S 276))
    $settings.add_LinkClicked({
        if (-not (Test-Path -LiteralPath $script:ConfigPath)) { Save-KeepList ([string[]]@($script:Config.keep)) }
        Start-Process notepad.exe -ArgumentList "`"$script:ConfigPath`""
    })

    $form.Controls.AddRange(@($title, $sub, $dot, $state, $detail, $memLbl, $bar, $btnClose, $btnRelaunch, $keepLink, $settings))

    $refreshMem = {
        $m = Get-MemoryStatus
        $script:MemRatio = if ($m.Total -gt 0) { 1.0 - ($m.Available / $m.Total) } else { 0 }
        $memLbl.Text = "Available memory:  $(Format-Bytes $m.Available)  of  $(Format-Bytes $m.Total)"
        $bar.Invalidate()
    }

    $refreshUi = {
        $closedNow = @(@($script:State.closed) | Where-Object { $_ })
        $any = $closedNow.Count -gt 0
        $form.Icon = if ($any) { $script:IconOn } else { $script:IconOff }
        $dot.ForeColor = if ($any) { $script:ColOn } else { $script:ColOff }
        if ($any) {
            $state.Text = "$($closedNow.Count) app(s) closed by Free RAM Manager"
            $since = ''
            try { $since = 'since ' + ([datetime]$script:State.since).ToString('ddd HH:mm') + ' · ' } catch { }
            $detail.Text = "${since}freed ~$(Format-Bytes ([double]$script:State.freedBytes)). Relaunch apps brings them back."
        } else {
            $state.Text = 'No apps closed'
            $detail.Text = if ($script:State.lastMessage) { $script:State.lastMessage } else { 'Each button shows a checklist first. Nothing happens until you confirm.' }
        }
        & $refreshMem
    }

    $setBusy = {
        param([string]$msg)
        if ($msg) {
            $btnClose.Enabled = $false; $btnRelaunch.Enabled = $false; $form.Cursor = 'WaitCursor'; $detail.Text = $msg
        } else {
            $btnClose.Enabled = $true; $btnRelaunch.Enabled = $true; $form.Cursor = 'Default'
        }
        [Windows.Forms.Application]::DoEvents()
    }
    $progress = { param([string]$msg) $detail.Text = $msg; & $refreshMem; [Windows.Forms.Application]::DoEvents() }

    $closeApps = {
        & $setBusy 'Looking at running apps…'
        $startup = Get-StartupEntries
        $groups = Get-AppCandidates $script:Config $startup
        & $setBusy $null
        & $refreshUi
        $pick = Show-Picker -Owner $form -Title 'Close apps' -Heading 'Close these apps?' `
            -Intro 'Checked apps will be closed (biggest first). Open windows are asked to close normally; you''ll be asked before anything with unsaved work is forced. Kept items are unchecked - check them to close too.' `
            -Columns @(@{ Text = 'App'; Width = 230 }, @{ Text = 'Memory'; Width = 80; Right = $true }, @{ Text = 'Kind'; Width = 230 }, @{ Text = 'Location'; Width = 420 }) `
            -Items $groups -Row { param($g) $g.Name; Format-Bytes $g.MemoryBytes; $g.Kind; $g.Exe } `
            -IsChecked { param($g) $g.DefaultChecked } -ConfirmText 'Close selected' -ShowMemory -KeepActions `
            -EmptyText 'No closable apps are running.'
        if (-not $pick) { return }

        & $setBusy 'Closing apps…'
        $r = Invoke-CloseApps $pick.Items $script:Config $progress
        # Add to what is already remembered, so Relaunch brings back every round.
        $closed = [Collections.ArrayList]@(@($script:State.closed) | Where-Object { $_ })
        $had = $closed.Count -gt 0
        foreach ($rec in $r.Records) {
            if (-not ($closed | Where-Object { $_.Exe -eq $rec.Exe -and [string]$_.Arguments -eq [string]$rec.Arguments })) { [void]$closed.Add($rec) }
        }
        $script:State = [pscustomobject]@{
            since       = $(if ($had -and $script:State.since) { $script:State.since } else { (Get-Date).ToString('o') })
            closed      = @($closed)
            closedCount = $closed.Count
            freedBytes  = $(if ($had) { [double]$script:State.freedBytes } else { 0.0 }) + $r.FreedBytes
            lastMessage = $null
        }
        Save-State $script:State
        & $setBusy $null
        & $refreshUi
        $notes = @()
        if ($r.Skipped.Count) { $notes += "Left running (you chose not to force them):`n" + (($r.Skipped | ForEach-Object { " • $($_.Group.Name)" }) -join "`n") }
        if ($r.Failed.Count)  { $notes += "Could not be closed (may need administrator rights):`n" + (($r.Failed | ForEach-Object { " • $($_.Group.Name)" }) -join "`n") }
        if ($notes) { [void][Windows.Forms.MessageBox]::Show(($notes -join "`n`n"), $script:AppName, 'OK', 'Information') }
    }

    $relaunchApps = {
        & $setBusy 'Looking for apps to relaunch…'
        $startup = Get-StartupEntries
        $items = @(Get-RelaunchItems $script:State $startup)
        & $setBusy $null
        & $refreshUi
        $pick = Show-Picker -Owner $form -Title 'Relaunch apps' -Heading 'Launch these apps?' `
            -Intro 'Apps closed by Free RAM Manager, plus your enabled startup apps that aren''t running. Running apps are left out.' `
            -Columns @(@{ Text = 'App'; Width = 200 }, @{ Text = 'Why'; Width = 290 }, @{ Text = 'Command'; Width = 520 }) `
            -Items $items -Row { param($x) $x.Name; $x.Source; (Get-LaunchText $x) } `
            -IsChecked { param($x) $x.Checked } -ConfirmText 'Launch selected' `
            -EmptyText 'Nothing to relaunch - everything is already running.'
        $launched = 0; $failed = @()
        if ($pick) {
            & $setBusy 'Launching apps…'
            $r = Invoke-Launch $pick.Items $progress
            $launched = $r.Launched; $failed = $r.Failed
        }
        # Remember only closed apps that are still missing: not running again and not launched just now.
        $left = @($items | Where-Object { $_.Record -and -not $_.Launched } | ForEach-Object { $_.Record })
        $script:State = [pscustomobject]@{
            since       = $(if ($left.Count) { $script:State.since } else { $null })
            closed      = $left
            closedCount = $left.Count
            freedBytes  = $(if ($left.Count) { [double]$script:State.freedBytes } else { 0.0 })
            lastMessage = $(if ($pick) { "Last relaunch $((Get-Date).ToString('ddd HH:mm')) · launched $launched app(s)." } else { $script:State.lastMessage })
        }
        Save-State $script:State
        & $setBusy $null
        & $refreshUi
        if ($failed.Count) {
            [void][Windows.Forms.MessageBox]::Show("These could not be started:`n`n" + ($failed -join "`n"), $script:AppName, 'OK', 'Warning')
        }
    }

    $runSafely = {
        param([scriptblock]$Action)
        try { & $Action }
        catch {
            & $setBusy $null
            & $refreshUi
            [void][Windows.Forms.MessageBox]::Show("Something went wrong:`n`n$($_.Exception.Message)`n`n$($_.ScriptStackTrace)", $script:AppName, 'OK', 'Error')
        }
    }
    $btnClose.add_Click({ & $runSafely $closeApps })
    $btnRelaunch.add_Click({ & $runSafely $relaunchApps })
    $timer = New-Object Windows.Forms.Timer
    $timer.Interval = 2000
    $timer.add_Tick({ if ($btnClose.Enabled) { & $refreshMem } })
    $timer.Start()

    & $refreshUi
    [void]$form.ShowDialog()
    $timer.Stop()
    $form.Dispose()
}

Show-MainWindow

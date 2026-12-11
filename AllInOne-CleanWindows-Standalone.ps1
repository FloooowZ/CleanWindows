# =============================================================================
# All-In-One Clean Windows (Self-Contained) - v3
# - Each task runs in an isolated job with a 5-minute TIMEOUT
#   (if it hangs, it is killed and the script moves on to the next one).
# - 100% silent installs (no windows, no console output).
# - Overall progress bar + per-task progress bar (in %).
# - All output files (log, summary, backups, restore script) go to Documents\CleanWindows,
#   which is opened in File Explorer at the end of the run.
# - Full log: Documents\CleanWindows\CLEANWINDOWSLOG.TXT
# - Summary (tasks, durations, warnings/errors): Documents\CleanWindows\CLEANWINDOWS-SUMMARY.TXT
# - Options: -List (lists the tasks) | -Only "NVIDIA,Services" | -Skip "Plex,Final Cleanup"
# - After reboot: Desktop\CLEANWINDOWS-AFTER-REBOOT.TXT (before / after comparison)
# =============================================================================

#Requires -Version 5.1

param(
    [string]$Only = '',   # e.g. -Only "NVIDIA,Services": only runs tasks whose name contains one of these words
    [string]$Skip = '',   # e.g. -Skip "Plex,Final Cleanup": skips these tasks
    [switch]$List,        # shows the task list (numbers / names) then exits
    [ValidateSet('Ask','Yes','No')]
    [string]$Launchers = 'Ask',  # game launchers (Steam, Escape From Tarkov): Ask = question at startup, Yes = install, No = skip
    [ValidateSet('Ask','Yes','No')]
    [string]$NvidiaProfile = 'Ask'   # NVIDIA Profile Inspector tweaks (max performance, V-Sync off, G-Sync off, ReBAR, unlimited shader cache): Ask / Yes / No
)

# === Admin elevation (automatic relaunch as Administrator, with Bypass) ===
Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass -Force -ErrorAction SilentlyContinue
$env:PSExecutionPolicyPreference = 'Bypass'   # inherited by child processes (jobs)
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]"Administrator")
if (-not $isAdmin) {
    if (-not $PSCommandPath) {
        # Running from memory (irm ... | iex): the script does not exist on disk, so it cannot be relaunched as administrator
        Write-Host "This script must run from a file. Download it first, then run it:" -ForegroundColor Yellow
        Write-Host '  irm "<URL>" -OutFile "$env:TEMP\AllInOne.ps1"; powershell -NoProfile -ExecutionPolicy Bypass -File "$env:TEMP\AllInOne.ps1"' -ForegroundColor Gray
        Start-Sleep -Seconds 8
        Exit
    }
    Write-Host "Requesting Administrator privileges..." -ForegroundColor Yellow
    try {
        $fwd = ''
        if ($Only) { $fwd += ' -Only "' + ($Only -replace '"', '') + '"' }
        if ($Skip) { $fwd += ' -Skip "' + ($Skip -replace '"', '') + '"' }
        if ($List) { $fwd += ' -List' }
        if ($Launchers -ne 'Ask') { $fwd += ' -Launchers ' + $Launchers }
        if ($NvidiaProfile -ne 'Ask') { $fwd += ' -NvidiaProfile ' + $NvidiaProfile }
        Start-Process PowerShell.exe -ArgumentList (("-NoProfile -ExecutionPolicy Bypass -File `"{0}`"" -f $PSCommandPath) + $fwd) -Verb RunAs -ErrorAction Stop
    } catch {
        Write-Host "Administrator rights are required (UAC was refused). Exiting." -ForegroundColor Red
        Start-Sleep -Seconds 3
    }
    Exit
}

$Host.UI.RawUI.WindowTitle = "All-In-One Clean Windows (Self-Contained)"
$Host.UI.RawUI.BackgroundColor = "Black"
Clear-Host

# === Settings ===
$TaskTimeoutSeconds = 300          # Timeout applied to EACH task (5 minutes)
$CleanUserDownloads = $true        # $true = also empties the Downloads folder at the end ($false to keep it)
$RunComponentCleanup = $true       # $true = component store cleanup (DISM): frees GBs but can take several minutes
$ProgressPreference = 'SilentlyContinue'   # PowerShell's own progress block is replaced by a clean one-line display (see Show-TaskLine)

# === Logging (file only: the console stays clean) ===
$docs = [Environment]::GetFolderPath('MyDocuments')
if (-not $docs) { $docs = Join-Path $env:USERPROFILE 'Documents' }
$docsRoot = $docs
$docs = Join-Path $docsRoot 'CleanWindows'   # single folder for logs, backups and reports
try { if (-not (Test-Path -LiteralPath $docs)) { New-Item -ItemType Directory -Path $docs -Force | Out-Null } } catch { }
# Older versions wrote these files directly in Documents: move them into the CleanWindows folder (baselines are kept)
foreach ($oldName in 'CLEANWINDOWSLOG.TXT', 'CleanWindows-Baseline.json', 'CleanWindows-ServicesBaseline.json', 'CleanWindows-RestoreServices.ps1', 'CleanWindows-RemovedGhostDevices.csv', 'CleanWindows-PostReboot.ps1') {
    $oldPath = Join-Path $docsRoot $oldName
    $newPath = Join-Path $docs $oldName
    if ((Test-Path -LiteralPath $oldPath) -and -not (Test-Path -LiteralPath $newPath)) { try { Move-Item -LiteralPath $oldPath -Destination $newPath -Force } catch { } }
}
$oldSummary = Join-Path ([Environment]::GetFolderPath('Desktop')) 'CLEANWINDOWS-SUMMARY.TXT'
if (Test-Path -LiteralPath $oldSummary) { try { Remove-Item -LiteralPath $oldSummary -Force } catch { } }
$logPath = Join-Path $docs "CLEANWINDOWSLOG.TXT"
$tempDir = Join-Path $env:TEMP "CleanWindows"

try { if (-not (Test-Path -LiteralPath $docs)) { New-Item -ItemType Directory -Path $docs -Force | Out-Null } } catch { }
New-Item -ItemType Directory -Path $tempDir -Force | Out-Null
# One id per run, shared by the NVIDIA download and install jobs (a stale nvidia_state.json must not be reused).
$script:CwRunId = [guid]::NewGuid().ToString('n')
try { Set-Content -LiteralPath (Join-Path $tempDir 'cleanwindows_run.id') -Value $script:CwRunId -Encoding Ascii -Force } catch { }

$script:ActiveLog = $logPath
$script:Problems  = New-Object 'System.Collections.Generic.List[string]'
$script:Checks    = New-Object 'System.Collections.Generic.List[string]'
$script:RunStart  = Get-Date

function Write-Log {
    param([string]$Message, [string]$Level = "INFO")
    $line = "[{0}] [{1}] {2}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), $Level, $Message
    if ($Level -in 'WARNING', 'ERROR', 'JOBERR') { $script:Problems.Add($line) }
    if ($Message -like 'CHECK *') { $script:Checks.Add($line) }
    try {
        [IO.File]::AppendAllText($script:ActiveLog, $line + "`r`n", [Text.Encoding]::UTF8)
    } catch {
        # Documents folder inaccessible (redirection, permissions...): fall back to %TEMP% so the log is NEVER lost
        $script:ActiveLog = Join-Path $env:TEMP 'CLEANWINDOWSLOG.TXT'
        try { [IO.File]::AppendAllText($script:ActiveLog, $line + "`r`n", [Text.Encoding]::UTF8) } catch { }
    }
}

Write-Log "=== All-In-One Clean Windows started ===" "INFO"
try {
    $os   = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop
    $cpuI = Get-CimInstance Win32_Processor -ErrorAction Stop | Select-Object -First 1
    $gpuI = (Get-CimInstance Win32_VideoController -ErrorAction SilentlyContinue | ForEach-Object { $_.Name }) -join ', '
    Write-Log ("OS: {0} (build {1}) | CPU: {2} | RAM: {3} GB | GPU: {4}" -f $os.Caption, $os.BuildNumber, $cpuI.Name, [math]::Round($os.TotalVisibleMemorySize / 1MB), $gpuI)
    Write-Log ("PowerShell: {0} | User: {1} | Script: {2} | Log: {3}" -f $PSVersionTable.PSVersion, $env:USERNAME, $PSCommandPath, $script:ActiveLog)
} catch { Write-Log "System information unavailable: $($_.Exception.Message)" "WARNING" }
try { if ((Get-Item -LiteralPath $script:ActiveLog -ErrorAction Stop).Length -le 0) { Write-Host "WARNING: the log file is empty - check write permissions on $script:ActiveLog" -ForegroundColor Yellow } } catch { }

# === BEFORE measurements (compared at the end of the script and after reboot) + machine type ===
function Get-SystemMetrics {
    $os  = Get-CimInstance Win32_OperatingSystem -ErrorAction SilentlyContinue
    $svc = @(Get-Service -ErrorAction SilentlyContinue)
    [ordered]@{
        Processes       = @(Get-Process -ErrorAction SilentlyContinue).Count
        Svchost         = @(Get-Process -Name svchost -ErrorAction SilentlyContinue).Count
        ServicesRunning = @($svc | Where-Object { $_.Status -eq 'Running' }).Count
        ServicesAuto    = @($svc | Where-Object { $_.StartType -eq 'Automatic' }).Count
        RamUsedGB       = [math]::Round(($os.TotalVisibleMemorySize - $os.FreePhysicalMemory) / 1MB, 2)
        FreeDiskGB      = [math]::Round((Get-PSDrive -Name C).Free / 1GB, 1)
    }
}
$script:Baseline     = $null
$script:BaselineRef  = $null
$script:BaselineFile = Join-Path $docs 'CleanWindows-Baseline.json'
try {
    $script:Baseline = Get-SystemMetrics
    Write-Log ("BASELINE (before): " + (($script:Baseline.GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join ' | '))
    if (Test-Path -LiteralPath $script:BaselineFile) {
        # Re-run: keep the very first measurement as the reference (true "before")
        $old = Get-Content -LiteralPath $script:BaselineFile -Raw | ConvertFrom-Json
        $script:BaselineRef = $old.Metrics
        Write-Log "Baseline from the first run kept as reference ($($old.Date))"
    } else {
        @{ Date = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'); Metrics = $script:Baseline } | ConvertTo-Json | Set-Content -LiteralPath $script:BaselineFile -Encoding UTF8
        $script:BaselineRef = [pscustomobject]$script:Baseline
    }
} catch { Write-Log "Baseline unavailable: $($_.Exception.Message)" "WARNING" }
$script:IsLaptop = $false
try {
    $ct = @((Get-CimInstance Win32_SystemEnclosure -ErrorAction Stop).ChassisTypes)
    $script:IsLaptop = (@($ct | Where-Object { $_ -in 8, 9, 10, 11, 12, 14, 18, 21, 30, 31, 32 }).Count -gt 0)
} catch { }
Write-Log ("Chassis: " + $(if ($script:IsLaptop) { 'portable (laptop) - battery-related settings are left alone' } else { 'desktop / VM' }))

# =============================================================================
# Functions available INSIDE each job (each task)
# Jobs communicate with the main script through text lines:
#   P|<percent>|<message>       -> task progress
#   L|<level>|<message>         -> log line
#   PID|<id>                    -> child process (killed on timeout)
# =============================================================================
$Init = {
    $ErrorActionPreference = 'Stop'
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

    function P { param([int]$Pct, [string]$Msg) "P|$Pct|$Msg" }
    function L { param([string]$Level, [string]$Msg) "L|$Level|$Msg" }

    # Change tracking: each task reports "X changed, Y already set" (read by Invoke-Task through a C| line)
    $global:CW_Changed = 0; $global:CW_Same = 0
    function Add-Changed { param([int]$N = 1) $global:CW_Changed += $N }
    function Add-Same    { param([int]$N = 1) $global:CW_Same += $N }

    # Normalizes a registry value for comparison (DWord/QWord as unsigned, arrays joined)
    function ConvertTo-RegCompare {
        param($Value, [string]$Type)
        if ($null -eq $Value) { return $null }
        switch ($Type) {
            'DWord'       { return [string]([int64]$Value -band 0xFFFFFFFFL) }
            'QWord'       { return [string]([decimal]$Value) }
            'Binary'      { return (@($Value) | ForEach-Object { ([byte]$_).ToString('X2') }) -join '' }
            'MultiString' { return (@($Value) -join "`n") }
            default       { return [string]$Value }
        }
    }

    # Writes a registry value ONLY if it differs (value or type). Counts changed / already set.
    function Set-Reg {
        param($Path, $Name, $Value, $Type = 'DWord')
        if (Test-Path -LiteralPath $Path) {
            try {
                $key = Get-Item -LiteralPath $Path -ErrorAction Stop
                $vn = if ($Name -eq '(default)') { '' } else { $Name }
                if (@($key.GetValueNames()) -contains $vn) {
                    $kind = [string]$key.GetValueKind($vn)
                    $cur = $key.GetValue($vn, $null, 'DoNotExpandEnvironmentNames')
                    if ($kind -eq $Type -and (ConvertTo-RegCompare $cur $Type) -ceq (ConvertTo-RegCompare $Value $Type)) { Add-Same; return }
                }
            } catch { }
        } else { New-Item -Path $Path -Force | Out-Null }
        Set-ItemProperty -LiteralPath $Path -Name $Name -Value $Value -Type $Type -Force
        Add-Changed
    }

    function Remove-Key {
        param($Path)
        if (Test-Path -LiteralPath $Path) {
            Remove-Item -LiteralPath $Path -Recurse -Force -ErrorAction SilentlyContinue
            Add-Changed
        } else { Add-Same }
    }

    # Is a program installed? Checks (in order) known files, the uninstall registry (HKLM, WOW6432Node, HKCU),
    # APPX packages, then "winget list" as a last resort. Returns $true / $false.
    function Test-AppInstalled {
        param([string]$NameRx = '', [string[]]$Paths = @(), [string]$Appx = '', [string]$WingetId = '')
        foreach ($pa in $Paths) { if ($pa -and (Test-Path -Path $pa)) { return $true } }
        if ($NameRx) {
            foreach ($u in 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall', 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall', 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall') {
                foreach ($e in @(Get-ChildItem -LiteralPath $u -ErrorAction SilentlyContinue)) {
                    $dn = $null
                    try { $dn = [string]$e.GetValue('DisplayName') } catch { }
                    if ($dn -and $dn -match $NameRx) { return $true }
                }
            }
        }
        if ($Appx -and (Get-AppxPackage -AllUsers -Name $Appx -ErrorAction SilentlyContinue)) { return $true }
        if ($WingetId) {
            $w = Get-WingetPath
            if ($w) {
                $r = Invoke-Native $w @('list', '--id', $WingetId, '--exact', '--accept-source-agreements', '--disable-interactivity')
                if ($r.Code -eq 0 -and $r.Out -match [regex]::Escape($WingetId)) { return $true }
            }
        }
        return $false
    }

    # Downloads from a list of URLs (fallback sources) - throws if all of them fail
    function Get-FileAny {
        param([string[]]$Urls, $Out, [int]$From = 0, [int]$To = 45)
        $ok = $false
        foreach ($u in $Urls) {
            try { Get-File $u $Out $From $To; $ok = $true; break }
            catch { L WARNING "Download failed ($u): $($_.Exception.Message)" }
        }
        if (-not $ok) { throw "All download sources failed" }
    }

    # API Windows (SystemParametersInfo / broadcast) to apply theme + animations IMMEDIATELY
    function Initialize-Native {
        if ('CleanWin.Native' -as [type]) { return }
        $sig = @(
            '[StructLayout(LayoutKind.Sequential)] public struct ANIMATIONINFO { public uint cbSize; public int iMinAnimate; }',
            '[DllImport("user32.dll", SetLastError=true, CharSet=CharSet.Auto)] public static extern bool SystemParametersInfo(uint a, uint b, string c, uint d);',
            '[DllImport("user32.dll", SetLastError=true)] public static extern bool SystemParametersInfo(uint a, uint b, IntPtr c, uint d);',
            '[DllImport("user32.dll", SetLastError=true)] public static extern bool SystemParametersInfo(uint a, uint b, ref ANIMATIONINFO c, uint d);',
            '[DllImport("user32.dll", SetLastError=true, CharSet=CharSet.Auto)] public static extern IntPtr SendMessageTimeout(IntPtr h, uint m, UIntPtr w, string l, uint f, uint t, out UIntPtr r);'
        ) -join "`n"
        Add-Type -Namespace CleanWin -Name Native -MemberDefinition $sig
    }

    # Adds Windows Defender exclusions (paths / processes)
    function Add-DefExclusion {
        param([string[]]$Paths = @(), [string[]]$Processes = @())
        $curEx = $null
        try { $curEx = Get-MpPreference -ErrorAction Stop } catch { }
        foreach ($x in $Paths) {
            if ($curEx -and @($curEx.ExclusionPath) -contains $x) { Add-Same; continue }
            try { Add-MpPreference -ExclusionPath $x -ErrorAction Stop; Add-Changed; L INFO "Defender exclusion added (path): $x" }
            catch { L WARNING "Defender exclusion NOT added for $x : $($_.Exception.Message.Split("`n")[0])" }
        }
        foreach ($x in $Processes) {
            if ($curEx -and @($curEx.ExclusionProcess) -contains $x) { Add-Same; continue }
            try { Add-MpPreference -ExclusionProcess $x -ErrorAction Stop; Add-Changed; L INFO "Defender exclusion added (process): $x" }
            catch { L WARNING "Defender exclusion NOT added for $x : $($_.Exception.Message.Split("`n")[0])" }
        }
    }

    # Lists third-party antivirus products registered in Security Center (excluding Windows Defender)
    function Get-ThirdPartyAV {
        try {
            Get-CimInstance -Namespace 'root/SecurityCenter2' -ClassName AntiVirusProduct -ErrorAction Stop |
                Where-Object { $_.displayName -notmatch 'Windows Defender|Microsoft Defender' } |
                ForEach-Object { $_.displayName }
        } catch { }
    }

    # Locates winget.exe (user alias or WindowsApps folder)
    function Get-WingetPath {
        $c = Get-Command winget.exe -ErrorAction SilentlyContinue
        if ($c) { return $c.Source }
        $p = Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps\winget.exe'
        if (Test-Path -LiteralPath $p) { return $p }
        $d = Get-ChildItem -Path "$env:ProgramFiles\WindowsApps\Microsoft.DesktopAppInstaller_*_x64__8wekyb3d8bbwe\winget.exe" -ErrorAction SilentlyContinue | Sort-Object FullName -Descending | Select-Object -First 1
        if ($d) { return $d.FullName }
        return $null
    }

    # Starts a hidden process with an estimated percentage. Exit code in $global:LastExitCode2.
    function Invoke-Proc {
        param([string]$Path, [string]$Arguments, [string]$WorkDir = '', [int]$From = 10, [int]$To = 95, [string]$Label = 'Working', [double]$Tau = 40)
        $sp = @{ FilePath = $Path; ArgumentList = $Arguments; WindowStyle = 'Hidden'; PassThru = $true }
        if ($WorkDir) { $sp.WorkingDirectory = $WorkDir }
        try { $p = Start-Process @sp } catch { throw "Cannot start '$Path' ($($_.Exception.Message))" }
        "PID|$($p.Id)"
        $sw = [Diagnostics.Stopwatch]::StartNew()
        while (-not $p.HasExited) {
            $pct = $From + [int](($To - $From) * (1 - [math]::Exp(-$sw.Elapsed.TotalSeconds / $Tau)))
            P $pct ("{0}... {1}s" -f $Label, [int]$sw.Elapsed.TotalSeconds)
            Start-Sleep -Milliseconds 1000
            $p.Refresh()
        }
        $p.WaitForExit()
        $global:LastExitCode2 = $p.ExitCode
    }

    # Silent install via winget (publisher's official source)
    function Install-Winget {
        param([string]$Id, [string]$Source = 'winget', [int]$From = 10, [int]$To = 95)
        $w = Get-WingetPath
        if (-not $w) { throw "winget not found" }
        $a = "install --id $Id --exact --source $Source --silent --accept-package-agreements --accept-source-agreements --disable-interactivity"
        Invoke-Proc $w $a '' $From $To "winget install $Id" 45
        $code = $global:LastExitCode2
        # 0 = OK ; -1978335135 = already installed; -1978335189 = nothing to update
        if ($code -in 0, -1978335135, -1978335189) {
            if ($code -eq 0) { Add-Changed } else { Add-Same }
            L INFO "winget: $Id OK (code $code)"
        }
        else { throw "winget install $Id failed (exit code $code)" }
    }

    # NVIDIA GPU present?
    function Get-NvidiaGpu {
        Get-CimInstance Win32_VideoController -ErrorAction SilentlyContinue | Where-Object { $_.PNPDeviceID -match 'VEN_10DE' -or $_.Name -match 'NVIDIA' }
    }

    # Checks a downloaded installer: real executable / MSI (not a web page) + digital signature (logged; rejected if tampered)
    function Test-InstallerFile {
        param([string]$Path)
        if (-not (Test-Path -LiteralPath $Path)) { return }
        $fs = [IO.File]::OpenRead($Path)
        try { $hdr = New-Object byte[] 4; [void]$fs.Read($hdr, 0, 4); $len = $fs.Length } finally { $fs.Close() }
        $isExe = ($hdr[0] -eq 0x4D -and $hdr[1] -eq 0x5A)      # "MZ"
        $isMsi = ($hdr[0] -eq 0xD0 -and $hdr[1] -eq 0xCF)      # OLE (MSI)
        if (-not ($isExe -or $isMsi)) {
            throw ("Downloaded file is not a valid installer ({0}, {1:N0} bytes, header {2}) - probably a web page or an interrupted download" -f (Split-Path $Path -Leaf), $len, (($hdr | ForEach-Object { $_.ToString('X2') }) -join ' '))
        }
        $sig = $null
        try { $sig = Get-AuthenticodeSignature -LiteralPath $Path -ErrorAction Stop } catch { }
        if ($sig) {
            $who = 'unsigned'
            if ($sig.SignerCertificate) { $who = [regex]::Match($sig.SignerCertificate.Subject, 'CN=("[^"]+"|[^,]+)').Groups[1].Value.Trim('"') }
            if ($sig.Status -eq 'HashMismatch') { throw ("Signature check FAILED for {0}: the file was altered after signing (hash mismatch) - installation cancelled" -f (Split-Path $Path -Leaf)) }
            L INFO ("Installer signature: {0} -> {1} [{2}]" -f (Split-Path $Path -Leaf), $who, $sig.Status)
        }
    }

    # Laptop? (chassis type) - battery / hibernation settings are then left as they are
    function Test-Laptop {
        try {
            $ct = @((Get-CimInstance Win32_SystemEnclosure -ErrorAction Stop).ChassisTypes)
            return (@($ct | Where-Object { $_ -in 8, 9, 10, 11, 12, 14, 18, 21, 30, 31, 32 }).Count -gt 0)
        } catch { return $false }
    }

    # Runs a native command without crashing the job (returns Code + Out)
    function Invoke-Native {
        param([string]$Exe, [string[]]$Arguments)
        $old = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        $out = & $Exe @Arguments 2>&1 | Out-String
        $code = $LASTEXITCODE
        $ErrorActionPreference = $old
        [pscustomobject]@{ Code = $code; Out = $out }
    }

    # Uninstalls APPX packages (all users + provisioned packages) with progress
    function Remove-AppxByName {
        param([string[]]$Patterns, [int]$From = 0, [int]$To = 100)
        P $From "Scanning installed apps"
        $all  = @(Get-AppxPackage -AllUsers -ErrorAction SilentlyContinue)
        $prov = @(Get-AppxProvisionedPackage -Online -ErrorAction SilentlyContinue)
        $targets = @($all | Where-Object { $n = $_.Name; @($Patterns | Where-Object { $n -like $_ }).Count -gt 0 })
        $provTargets = @($prov | Where-Object { $n = $_.DisplayName; @($Patterns | Where-Object { $n -like $_ }).Count -gt 0 })
        $total = $targets.Count + $provTargets.Count
        if ($total -eq 0) { Add-Same; L INFO "No matching app found (already removed)"; P $To "Nothing to remove"; return }
        $i = 0
        # 1) Remove the provisioning first: once the installed package is removed, Windows can no longer find its files
        #    and Remove-AppxProvisionedPackage fails with "path not found".
        foreach ($pp in $provTargets) {
            $i++
            P ($From + [int](($To - $From) * $i / $total)) "Deprovisioning $($pp.DisplayName)"
            try {
                Remove-AppxProvisionedPackage -Online -PackageName $pp.PackageName -ErrorAction Stop | Out-Null
                Add-Changed
                L INFO "Deprovisioned: $($pp.DisplayName)"
            } catch {
                $msg = $_.Exception.Message.Split("`n")[0]
                if ($msg -match 'introuvable|not found|cannot find|0x80070002|0x80070003') { Add-Same; L INFO "Already deprovisioned: $($pp.DisplayName)" }
                else { L WARNING "Could not deprovision $($pp.DisplayName): $msg" }
            }
        }
        # 2) Then remove the installed packages (all users)
        foreach ($pkg in $targets) {
            $i++
            P ($From + [int](($To - $From) * $i / $total)) "Removing $($pkg.Name)"
            if ($pkg.NonRemovable) { L INFO "System package, skipped: $($pkg.Name)"; continue }
            try {
                Remove-AppxPackage -Package $pkg.PackageFullName -AllUsers -ErrorAction Stop | Out-Null
                Add-Changed
                L INFO "Removed: $($pkg.Name)"
            } catch { L WARNING "Could not remove $($pkg.Name): $($_.Exception.Message.Split("`n")[0])" }
        }
    }

    # Download with real percentage
    function Get-File {
        param($Url, $Out, [int]$From = 0, [int]$To = 50)
        $req = [Net.HttpWebRequest]::Create($Url)
        $req.UserAgent = 'Mozilla/5.0'
        $req.Timeout = 30000
        $resp = $req.GetResponse()
        $total = $resp.ContentLength
        $in = $resp.GetResponseStream()
        $fs = [IO.File]::Create($Out)
        try {
            $buf = New-Object byte[] 81920
            $done = 0
            $last = [DateTime]::MinValue
            while (($n = $in.Read($buf, 0, $buf.Length)) -gt 0) {
                $fs.Write($buf, 0, $n)
                $done += $n
                if (([DateTime]::Now - $last).TotalMilliseconds -ge 250) {
                    $last = [DateTime]::Now
                    if ($total -gt 0) { $pct = $From + [int](($To - $From) * $done / $total) } else { $pct = $From }
                    P $pct ("Downloading {0:N1} MB" -f ($done / 1MB))
                }
            }
        } finally {
            $fs.Close(); $in.Close(); $resp.Close()
        }
        P $To "Download complete"
        L INFO "Downloaded: $Url"
    }

    # Silent install (hidden window) - the % is a time-based estimate
    function Invoke-Installer {
        param($Path, $Arguments, [int]$From = 50, [int]$To = 98)
        if ($Path -match '\.(exe|msi)$') { Test-InstallerFile $Path }
        try { $p = Start-Process -FilePath $Path -ArgumentList $Arguments -WindowStyle Hidden -PassThru } catch { throw "Cannot start '$Path' ($($_.Exception.Message))" }
        "PID|$($p.Id)"
        $sw = [Diagnostics.Stopwatch]::StartNew()
        while (-not $p.HasExited) {
            $pct = $From + [int](($To - $From) * (1 - [math]::Exp(-$sw.Elapsed.TotalSeconds / 30)))
            P $pct ("Silent install... {0}s" -f [int]$sw.Elapsed.TotalSeconds)
            Start-Sleep -Milliseconds 1000
            $p.Refresh()
        }
        $p.WaitForExit()
        $code = $p.ExitCode
        # 0 = OK, 3010/1641 = OK (reboot required), 1638 = already installed (newer version)
        if ($code -in 0, 1638, 1641, 3010) {
            if ($code -eq 1638) { Add-Same } else { Add-Changed }
            L INFO "Installer finished: $(Split-Path $Path -Leaf) (ExitCode: $code)"
        } else {
            throw "Installer $(Split-Path $Path -Leaf) failed (ExitCode: $code)"
        }
        P 100 "Done"
    }
}

# --- IMPORTANT: Start-Job passes -InitializationScript on the command line (base64 UTF-16, Windows limit = 32,767 characters).
# So the shared functions are written to a file and the job only receives one line that loads it.
$initFile = Join-Path $tempDir 'cleanwindows_init.ps1'
Set-Content -LiteralPath $initFile -Value $Init.ToString() -Encoding UTF8
$InitLoader = [scriptblock]::Create("Invoke-Expression ([System.IO.File]::ReadAllText('" + $initFile.Replace("'", "''") + "'))")

# =============================================================================
# Runs a task in a job with timeout + progress bars
# =============================================================================
$script:Summary = @()

# Console display: one line per task, redrawn in place (no flickering PowerShell progress block)
$script:BarFull  = [string][char]0x2588   # full block
$script:BarEmpty = [string][char]0x2591   # light shade
$script:Spinner  = @('|', '/', '-', '\')
function Get-ConsoleWidth {
    # Smallest of window / buffer width (a line longer than the window wraps and breaks the in-place redraw)
    $ws = @()
    try { $ws += $Host.UI.RawUI.WindowSize.Width } catch { }
    try { $ws += $Host.UI.RawUI.BufferSize.Width } catch { }
    try { $ws += [Console]::WindowWidth } catch { }
    $ws = @($ws | Where-Object { $_ -gt 20 })
    if ($ws.Count -eq 0) { return 80 }
    return [Math]::Min(140, ($ws | Measure-Object -Minimum).Minimum)
}
function Get-Bar {
    param([int]$Pct, [int]$Width = 20)
    $n = [int][Math]::Round($Width * [Math]::Max(0, [Math]::Min(100, $Pct)) / 100)
    return ($script:BarFull * $n) + ($script:BarEmpty * ($Width - $n))
}
# Draws (or redraws) the current task line: " [ 3/42]  ####----  45%  Task name - step   12s"
function Show-TaskLine {
    param([int]$Index, [int]$Total, [int]$Pct, [string]$Name, [string]$Msg, [string]$Tail, [string]$BarColor = 'Red', [string]$TextColor = 'Gray', [switch]$Final)
    $width = Get-ConsoleWidth
    $head  = " [{0,2}/{1}] " -f $Index, $Total
    $bar   = Get-Bar $Pct
    $pctS  = " {0,3}%  " -f $Pct
    $tailS = if ($Tail) { "  $Tail" } else { '' }
    $text  = if ($Msg) { "$Name - $Msg" } else { $Name }
    $room  = $width - 2 - $head.Length - $bar.Length - $pctS.Length - $tailS.Length
    if ($room -lt 10) {
        # Narrow window: shorter bar so the line still fits on one row
        $bar  = Get-Bar $Pct 10
        $room = [Math]::Max(5, $width - 2 - $head.Length - $bar.Length - $pctS.Length - $tailS.Length)
    }
    if ($text.Length -gt $room) { $text = $text.Substring(0, $room - 3) + '...' }
    $text  = $text.PadRight($room)
    Write-Host "`r" -NoNewline
    Write-Host $head -NoNewline -ForegroundColor DarkGray
    Write-Host $bar -NoNewline -ForegroundColor $BarColor
    Write-Host $pctS -NoNewline -ForegroundColor White
    Write-Host $text -NoNewline -ForegroundColor $TextColor
    if ($Final) { Write-Host $tailS -ForegroundColor $BarColor } else { Write-Host $tailS -NoNewline -ForegroundColor DarkGray }
}

function Invoke-Task {
    param([string]$Name, [scriptblock]$Script, [int]$Index, [int]$Total, [int]$Timeout = 0)
    if (-not $Timeout) { $Timeout = $TaskTimeoutSeconds }

    Write-Log ">>> [$Index/$Total] $Name (timeout: ${Timeout}s)" "INFO"
    # Wrapper: runs the task, then reports its change counters ("C|changed|already set")
    $wrapper = {
        param($a1, $a2, $a3, $a4, $body)
        $global:CW_Changed = 0; $global:CW_Same = 0
        & ([scriptblock]::Create($body)) $a1 $a2 $a3 $a4
        "C|$($global:CW_Changed)|$($global:CW_Same)"
    }
    $job = Start-Job -InitializationScript $InitLoader -ScriptBlock $wrapper -ArgumentList $tempDir, $PSCommandPath, $CleanUserDownloads, $RunComponentCleanup, $Script.ToString()
    $nChanged = 0; $nSame = 0
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $pct = 0; $msg = "Starting"; $procId = $null
    $hadError = $false; $hadWarn = $false; $timedOut = $false; $skipped = $false
    $jobErrors = New-Object 'System.Collections.Generic.List[string]'
    $stray = 0

    while ($true) {
        $running = ($job.State -eq 'Running')

        $received = @(Receive-Job $job -ErrorAction SilentlyContinue -ErrorVariable jobEv)
        foreach ($ev in @($jobEv)) { $m = ($ev | Out-String).Trim(); if ($m -and -not $jobErrors.Contains($m)) { $jobErrors.Add($m) } }
        foreach ($line in $received) {
            if ($line -isnot [string]) { continue }
            $parts = $line.Split('|', 3)
            if ($parts[0] -notin 'P', 'L', 'PID', 'C' -and $stray -lt 5 -and $line.Trim()) { $stray++; Write-Log "Unexpected task output: $line" "DEBUG" }
            switch ($parts[0]) {
                'P'   { $pct = [int]$parts[1]; $msg = $parts[2] }
                'L'   {
                    $lvl = $parts[1]
                    if ($lvl -eq 'SKIP') { $skipped = $true; $lvl = 'INFO' }      # task not applicable: not a warning
                    Write-Log $parts[2] $lvl
                    if ($lvl -eq 'ERROR')   { $hadError = $true }
                    if ($lvl -eq 'WARNING') { $hadWarn = $true }
                }
                'PID' { $procId = [int]$parts[1] }
                'C'   { $nChanged = [int]$parts[1]; $nSame = [int]$parts[2] }
            }
        }

        $pct = [Math]::Max(0, [Math]::Min(100, $pct))
        $overall = [int]((($Index - 1) * 100 + $pct) / $Total)
        $spin = $script:Spinner[[int]($sw.Elapsed.TotalMilliseconds / 200) % 4]
        Show-TaskLine -Index $Index -Total $Total -Pct $pct -Name $Name -Msg $msg -Tail ("{0} {1,4}s" -f $spin, [int]$sw.Elapsed.TotalSeconds)
        try { $Host.UI.RawUI.WindowTitle = "CleanWindows - $overall% - task $Index/$Total" } catch { }

        if (-not $running) { break }
        if ($sw.Elapsed.TotalSeconds -ge $Timeout) { $timedOut = $true; break }
        Start-Sleep -Milliseconds 200
    }

    if ($timedOut) {
        Write-Log "Timeout after $Timeout seconds: $Name - task killed, moving on" "WARNING"
        Stop-Job $job -ErrorAction SilentlyContinue
        if ($procId) { & taskkill.exe /PID $procId /T /F *> $null }
    } elseif ($job.State -eq 'Failed') {
        $hadError = $true
        Write-Log "Job failed: $($job.ChildJobs[0].JobStateInfo.Reason.Message)" "ERROR"
    }
    # Non-fatal errors emitted by the task (kept for diagnostics)
    foreach ($je in ($jobErrors | Select-Object -First 8)) { Write-Log ("[{0}] {1}" -f $Name, ($je -replace '\s+', ' ')) "JOBERR" }
    Remove-Job $job -Force -ErrorAction SilentlyContinue

    # Single-line result, with a text bar
    if ($timedOut)      { $status = "TIMEOUT (skipped)"; $color = "Yellow"; $final = $pct }
    elseif ($hadError)  { $status = "ERROR (see log)";    $color = "Red";    $final = $pct }
    elseif ($hadWarn)   { $status = "OK (warnings)";      $color = "Yellow"; $final = 100 }
    elseif ($skipped)   { $status = "SKIPPED (n/a)";      $color = "DarkGray"; $final = 100 }
    elseif ($nChanged -eq 0 -and $nSame -gt 0) { $status = "ALREADY APPLIED"; $color = "DarkGreen"; $final = 100 }
    else                { $status = "OK";                 $color = "Green";  $final = 100 }
    if ($nChanged + $nSame -gt 0) { Write-Log "$Name : $nChanged changed, $nSame already set" "INFO" }

    $secs = [int]$sw.Elapsed.TotalSeconds
    # Final line for this task (replaces the live line): bar + status in its color
    Show-TaskLine -Index $Index -Total $Total -Pct $final -Name $Name -Msg '' -Tail ("{0}  {1,4}s" -f $status, $secs) -BarColor $color -TextColor White -Final
    Write-Log "<<< $Name : $status (${secs}s)" $(if ($timedOut -or $hadError) { "WARNING" } else { "SUCCESS" })
    $script:Summary += [pscustomobject]@{ Name = $Name; Status = $status; Seconds = $secs; Changed = $nChanged; Same = $nSame }
}

# =============================================================================
# TASK DEFINITIONS
# Each task runs in its own job (so it is subject to the timeout).
# =============================================================================
$Tasks = @(

    # Restore point: safety net BEFORE any change
    @{ Name = "System Restore Point (safety)"; Script = {
        param($tempDir)
        $key = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\SystemRestore'
        $old = $null
        try {
            P 0 "Enabling System Protection"
            try { Enable-ComputerRestore -Drive "$env:SystemDrive\" -ErrorAction Stop; L INFO "System Protection enabled on $env:SystemDrive" }
            catch { L INFO "System Protection: $($_.Exception.Message.Split("`n")[0])" }
            # Windows allows only 1 restore point per 24 h: lift that limit while creating it
            try { $old = (Get-ItemProperty -LiteralPath $key -Name 'SystemRestorePointCreationFrequency' -ErrorAction Stop).SystemRestorePointCreationFrequency } catch { }
            Set-Reg $key 'SystemRestorePointCreationFrequency' 0
            P 15 "Creating restore point (can take up to a minute)"
            try {
                Checkpoint-Computer -Description "Before All-In-One Clean Windows" -RestorePointType MODIFY_SETTINGS -ErrorAction Stop
                L SUCCESS "Restore point created: 'Before All-In-One Clean Windows' (Windows > Create a restore point > System Restore)"
            } catch { L WARNING "Restore point NOT created: $($_.Exception.Message.Split("`n")[0])" }
            P 100 "Done"
        } catch { L ERROR "Restore point step failed: $($_.Exception.Message)" }
        finally {
            try {
                if ($null -ne $old) { Set-Reg $key 'SystemRestorePointCreationFrequency' $old }
                else { Remove-ItemProperty -LiteralPath $key -Name 'SystemRestorePointCreationFrequency' -ErrorAction SilentlyContinue }
            } catch { }
            $global:CW_Changed = 0; $global:CW_Same = 0
        }
    } },

    # VC++ x64
    @{ Name = "Visual C++ Redistributable x64"; Script = {
        param($tempDir)
        try {
            if (Test-AppInstalled -NameRx 'Microsoft Visual C\+\+ 20(15|17|19|22).*Redistributable \(x64\)' -Paths @() ) {
                $rk = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\VisualStudio\14.0\VC\Runtimes\x64' -ErrorAction SilentlyContinue
                Add-Same; P 100 "Already installed"; Add-Same; L SUCCESS "VC++ x64 already installed ($($rk.Version)) - skipped"; return
            }
            $f = Join-Path $tempDir "vc_redist_x64.exe"
            P 0 "Downloading"
            Get-File "https://aka.ms/vc14/vc_redist.x64.exe" $f 0 50
            Invoke-Installer $f "/quiet /norestart" 50 98
            L SUCCESS "VC++ x64 installed"
        } catch { L ERROR $_.Exception.Message }
    } },

    # VC++ x86
    @{ Name = "Visual C++ Redistributable x86"; Script = {
        param($tempDir)
        try {
            if (Test-AppInstalled -NameRx 'Microsoft Visual C\+\+ 20(15|17|19|22).*Redistributable \(x86\)') {
                $rk = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\VisualStudio\14.0\VC\Runtimes\x86' -ErrorAction SilentlyContinue
                Add-Same; P 100 "Already installed"; Add-Same; L SUCCESS "VC++ x86 already installed ($($rk.Version)) - skipped"; return
            }
            $f = Join-Path $tempDir "vc_redist_x86.exe"
            P 0 "Downloading"
            Get-File "https://aka.ms/vc14/vc_redist.x86.exe" $f 0 50
            Invoke-Installer $f "/quiet /norestart" 50 98
            L SUCCESS "VC++ x86 installed"
        } catch { L ERROR $_.Exception.Message }
    } },

    # DirectX
    @{ Name = "DirectX End-User Runtime"; Script = {
        param($tempDir)
        try {
            # Legacy DirectX 9-11 runtime (d3dx9_43 / xinput1_3 / d3dcompiler_43) already present in both System32 and SysWOW64?
            $dxFiles = foreach ($d in "$env:SystemRoot\System32", "$env:SystemRoot\SysWOW64") { foreach ($dll in 'd3dx9_43.dll', 'xinput1_3.dll', 'd3dcompiler_43.dll') { Join-Path $d $dll } }
            if (@($dxFiles | Where-Object { -not (Test-Path -LiteralPath $_) }).Count -eq 0) { Add-Same; P 100 "Already installed"; Add-Same; L SUCCESS "DirectX End-User Runtime already installed - skipped"; return }
            $f = Join-Path $tempDir "dxwebsetup.exe"
            P 0 "Downloading"
            Get-File "https://download.microsoft.com/download/1/7/1/1718CCC4-6315-4D8E-9543-8E28A4E18C4C/dxwebsetup.exe" $f 0 40
            Invoke-Installer $f "/Q" 40 98
            L SUCCESS "DirectX installed"
        } catch { L ERROR $_.Exception.Message }
    } },

    # Context Menu
    @{ Name = "Context Menu Clean"; Script = {
        param($tempDir)
        try {
            $blocked = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Shell Extensions\Blocked'
            $steps = @(
                { Set-Reg 'HKCU:\Software\Classes\CLSID\{86ca1aa0-34aa-4e8b-a509-50c905bae2a2}\InprocServer32' '(default)' '' 'String' },
                { Set-Reg 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\Explorer' 'NoCustomizeThisFolder' 1 },
                { Remove-Key 'Registry::HKEY_CLASSES_ROOT\Folder\shell\pintohome' },
                { Remove-Key 'Registry::HKEY_CLASSES_ROOT\*\shell\pintohomefile' },
                { Remove-Key 'Registry::HKEY_CLASSES_ROOT\exefile\shellex\ContextMenuHandlers\Compatibility' },
                { Set-Reg $blocked '{9F156763-7844-4DC4-B2B1-901F640F5155}' '' 'String' },
                { Set-Reg $blocked '{09A47860-11B0-4DA5-AFA5-26D86198A780}' '' 'String' },
                { Set-Reg $blocked '{f81e9010-6ea4-11ce-a7ff-00aa003ca9f6}' '' 'String' },
                { Remove-Key 'Registry::HKEY_CLASSES_ROOT\Folder\ShellEx\ContextMenuHandlers\Library Location' },
                { Remove-Key 'Registry::HKEY_CLASSES_ROOT\AllFilesystemObjects\shellex\ContextMenuHandlers\ModernSharing' },
                { Set-Reg 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer' 'NoPreviousVersionsPage' 1 },
                { Remove-Key 'Registry::HKEY_CLASSES_ROOT\AllFilesystemObjects\shellex\ContextMenuHandlers\SendTo' }
            )
            $i = 0
            foreach ($s in $steps) {
                & $s
                $i++
                P ([int](100 * $i / $steps.Count)) "Step $i/$($steps.Count)"
            }
            L SUCCESS "Context Menu cleaned"
        } catch { L ERROR "Context Menu failed: $($_.Exception.Message)" }
    } },

    # AI: Copilot / Recall / Click to Do
    @{ Name = "AI Bloatware Removal (Copilot / Recall)"; Script = {
        param($tempDir)
        try {
            P 0 "Stopping Copilot processes"
            foreach ($pn in 'Copilot', 'CopilotRuntime') { Stop-Process -Name $pn -Force -ErrorAction SilentlyContinue }

            # Policies + hide the Copilot button
            $steps = @(
                { Set-Reg 'HKCU:\Software\Policies\Microsoft\Windows\WindowsCopilot' 'TurnOffWindowsCopilot' 1 },
                { Set-Reg 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsCopilot' 'TurnOffWindowsCopilot' 1 },
                { Set-Reg 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsAI' 'DisableAIDataAnalysis' 1 },
                { Set-Reg 'HKCU:\Software\Policies\Microsoft\Windows\WindowsAI' 'DisableAIDataAnalysis' 1 },
                { Set-Reg 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsAI' 'AllowRecallEnablement' 0 },
                { Set-Reg 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsAI' 'DisableClickToDo' 1 },
                { Set-Reg 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced' 'ShowCopilotButton' 0 }
            )
            $i = 0
            foreach ($s in $steps) { & $s; $i++; P (5 + [int](25 * $i / $steps.Count)) "Policy $i/$($steps.Count)" }
            L INFO "Copilot / Recall / Click to Do policies applied"

            # AI apps
            Remove-AppxByName @(
                'Microsoft.Copilot',
                'Microsoft.Windows.Copilot',
                'Microsoft.Windows.Ai.Copilot.Provider',
                'MicrosoftWindows.Client.AIX',
                'MicrosoftWindows.Client.CoreAI'
            ) 30 70

            # Windows Recall feature
            P 70 "Checking Windows Recall feature"
            try {
                $f = Get-WindowsOptionalFeature -Online -FeatureName Recall -ErrorAction Stop
                if ($f -and $f.State -eq 'Enabled') {
                    P 80 "Removing Windows Recall"
                    Disable-WindowsOptionalFeature -Online -FeatureName Recall -NoRestart -ErrorAction Stop | Out-Null
                    Add-Changed
                    L INFO "Windows Recall feature disabled"
                } else { L INFO "Windows Recall feature not enabled / not present" }
            } catch { L INFO "Recall feature not available on this Windows build" }
            P 100 "Done"
            L SUCCESS "AI bloatware removed / disabled"
        } catch { L ERROR "AI removal failed: $($_.Exception.Message)" }
    } },

    # APPX packages useless for gaming
    @{ Name = "Useless Apps Removal (APPX)"; Script = {
        param($tempDir)
        try {
            # Intentionally kept: Microsoft Store, winget (App Installer), Calculator, Terminal, Snipping Tool, Notepad,
            # codecs (HEVC/AV1/WebP...), runtimes (VCLibs, .NET Native, UI.Xaml), NVIDIA/AMD/Realtek control panels.
            Remove-AppxByName @(
                'Clipchamp.Clipchamp',
                'Microsoft.549981C3F5F10',
                'Microsoft.BingNews', 'Microsoft.BingWeather', 'Microsoft.BingSearch', 'Microsoft.BingFinance', 'Microsoft.BingSports',
                'Microsoft.GetHelp', 'Microsoft.Getstarted',
                'Microsoft.MicrosoftOfficeHub',
                'Microsoft.MicrosoftSolitaireCollection',
                'Microsoft.MicrosoftStickyNotes',
                'Microsoft.Todos',
                'Microsoft.PowerAutomateDesktop',
                'Microsoft.WindowsFeedbackHub',
                'Microsoft.WindowsMaps',
                'Microsoft.YourPhone', 'MicrosoftWindows.CrossDevice',
                'Microsoft.ZuneMusic', 'Microsoft.ZuneVideo',
                'Microsoft.People',
                'Microsoft.Office.OneNote',
                'Microsoft.OutlookForWindows',
                'Microsoft.Windows.DevHome',
                'MicrosoftCorporationII.QuickAssist',
                'MicrosoftCorporationII.MicrosoftFamily',
                'MicrosoftTeams', 'MSTeams',
                'Microsoft.SkypeApp',
                'Microsoft.MixedReality.Portal',
                'Microsoft.Microsoft3DViewer',
                'Microsoft.MSPaint',
                'Microsoft.WindowsSoundRecorder',
                'Microsoft.WindowsAlarms',
                'Microsoft.Wallet',
                'Microsoft.MicrosoftJournal',
                'Microsoft.Whiteboard',
                'Microsoft.StartExperiencesApp',
                'Microsoft.Windows.Photos',
                'Microsoft.WindowsCamera',
                'Microsoft.Paint',
                'Microsoft.WindowsCommunicationsApps',
                'Microsoft.BingTranslator',
                'Microsoft.OneConnect',
                'Microsoft.Print3D',
                'Microsoft.MicrosoftPCManager',
                'MicrosoftCorporationII.Windows365',
                'Microsoft.Edge.GameAssist',
                'Microsoft.WidgetsPlatformRuntime',
                '*WhatsApp*', '*LinkedIn*', '*Messenger*', '*Telegram*', '*Snapchat*', '*Pinterest*',
                '*Duolingo*', '*Evernote*', '*PicsArt*', '*Flipboard*', '*Hulu*', '*Plex*',
                'AdobeSystemsIncorporated.*', '*McAfee*', '*Norton*', '*ExpressVPN*', '*Dropbox*',
                'Microsoft.Windows.NarratorQuickStart',
                'MicrosoftWindows.Client.WebExperience',
                'LinkedIn.LinkedIn',
                'Disney.*', 'SpotifyAB.SpotifyMusic', '*Netflix*', 'AmazonVideo.PrimeVideo',
                '*CandyCrush*', 'king.com.*', '*TikTok*', '*Facebook*', '*Instagram*', '*Twitter*'
            ) 0 90

            # Prevents Windows from reinstalling WhatsApp, LinkedIn, etc. ("suggested" Store apps)
            P 90 "Disabling consumer features"
            $cc = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\CloudContent'
            Set-Reg $cc 'DisableWindowsConsumerFeatures' 1
            Set-Reg $cc 'DisableSoftLanding' 1
            Set-Reg $cc 'DisableCloudOptimizedContent' 1
            P 100 "Done"
            L SUCCESS "Useless apps removal completed (consumer features disabled)"
        } catch { L ERROR "Apps removal failed: $($_.Exception.Message)" }
    } },

    # Xbox / Gamebar
    @{ Name = "Xbox / Gamebar Uninstall"; Script = {
        param($tempDir)
        try {
            P 0 "Stopping Xbox / GameBar processes"
            foreach ($pn in 'GameBar', 'GameBarPresenceWriter', 'GameBarFTServer', 'XboxPcApp', 'XboxAppServices') {
                Stop-Process -Name $pn -Force -ErrorAction SilentlyContinue
            }

            # Apps: Xbox, Game Bar, Gaming Services, Xbox Identity Provider, TCUI, overlays...
            Remove-AppxByName @('Microsoft.Xbox*', 'Microsoft.Gaming*') 5 60

            # Xbox services: stopped and disabled (Start=4)
            P 60 "Disabling Xbox services"
            foreach ($svc in 'XblAuthManager', 'XblGameSave', 'XboxGipSvc', 'XboxNetApiSvc', 'GamingServices', 'GamingServicesNet') {
                $k = "HKLM:\SYSTEM\CurrentControlSet\Services\$svc"
                if (Test-Path -LiteralPath $k) {
                    Stop-Service -Name $svc -Force -ErrorAction SilentlyContinue
                    Set-Reg $k 'Start' 4
                    L INFO "Service disabled: $svc"
                }
            }

            # Registry: capture / Game DVR / controller button
            P 75 "Registry"
            $steps = @(
                { Set-Reg 'HKCU:\System\GameConfigStore' 'GameDVR_Enabled' 0 },
                { Set-Reg 'HKCU:\Software\Microsoft\Windows\CurrentVersion\GameDVR' 'AppCaptureEnabled' 0 },
                { Set-Reg 'HKCU:\Software\Microsoft\GameBar' 'UseNexusForGameBarEnabled' 0 },
                { Set-Reg 'HKCU:\Software\Microsoft\GameBar' 'GamepadNexusChordEnabled' 0 },
                { Set-Reg 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\GameDVR' 'AllowGameDVR' 0 }
            )
            $j = 0
            foreach ($s in $steps) { & $s; $j++; P (75 + [int](15 * $j / $steps.Count)) "Registry $j/$($steps.Count)" }

            # Avoids the "Get an app to open ms-gamingoverlay" popup (Win+G / controller Xbox button)
            P 92 "Blocking ms-gamebar popup"
            foreach ($proto in 'ms-gamebar', 'ms-gamingoverlay') {
                $b = "Registry::HKEY_CLASSES_ROOT\$proto"
                Set-Reg $b '(default)' "URL:$proto" 'String'
                Set-Reg $b 'URL Protocol' '' 'String'
                Set-Reg "$b\shell\open\command" '(default)' '%SystemRoot%\System32\systray.exe' 'ExpandString'
            }
            P 100 "Done"
            L SUCCESS "Xbox / Gamebar uninstalled and disabled"
        } catch { L ERROR "Xbox / Gamebar failed: $($_.Exception.Message)" }
    } },

    # OneDrive
    @{ Name = "OneDrive Uninstall"; Script = {
        param($tempDir)
        try {
            P 0 "Stopping OneDrive"
            foreach ($pn in 'OneDrive', 'OneDriveSetup', 'FileCoAuth') { Stop-Process -Name $pn -Force -ErrorAction SilentlyContinue }
            Start-Sleep -Seconds 2

            $docs = [Environment]::GetFolderPath('MyDocuments')
            if ($docs -like '*OneDrive*') { L WARNING "Documents is redirected to OneDrive ($docs): your files are NOT deleted, they stay in that folder" }

            P 10 "Policy + startup entries"
            Set-Reg 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\OneDrive' 'DisableFileSyncNGSC' 1
            foreach ($rn in 'OneDrive', 'OneDriveSetup') {
                try { Remove-ItemProperty -LiteralPath 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run' -Name $rn -ErrorAction Stop } catch { }
            }
            Get-ScheduledTask -TaskName 'OneDrive*' -ErrorAction SilentlyContinue | Unregister-ScheduledTask -Confirm:$false -ErrorAction SilentlyContinue

            P 20 "Uninstalling OneDrive"
            # Uninstall commands: registry (per-user / per-machine install) then known locations
            $cmds = New-Object 'System.Collections.Generic.List[object]'
            foreach ($rk in 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\OneDriveSetup.exe',
                            'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\OneDriveSetup.exe',
                            'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\OneDriveSetup.exe') {
                $us = $null
                try { $us = [string](Get-ItemProperty -LiteralPath $rk -ErrorAction Stop).UninstallString } catch { }
                if (-not $us) { continue }
                $exe = $null; $argl = ''
                if ($us -match '^\s*"([^"]+)"\s*(.*)$') { $exe = $Matches[1]; $argl = $Matches[2] }
                elseif ($us -match '^\s*(\S+?\.exe)\s*(.*)$') { $exe = $Matches[1]; $argl = $Matches[2] }
                if ($exe -and (Test-Path -LiteralPath $exe)) { $cmds.Add(@($exe, $(if ($argl) { $argl } else { '/uninstall' }))) }
            }
            foreach ($c in "$env:SystemRoot\SysWOW64\OneDriveSetup.exe", "$env:SystemRoot\System32\OneDriveSetup.exe") {
                if (Test-Path -LiteralPath $c) { $cmds.Add(@($c, '/uninstall')) }
            }
            foreach ($g in "$env:ProgramFiles\Microsoft OneDrive\*\OneDriveSetup.exe", "${env:ProgramFiles(x86)}\Microsoft OneDrive\*\OneDriveSetup.exe", "$env:LOCALAPPDATA\Microsoft\OneDrive\*\OneDriveSetup.exe") {
                foreach ($f in @(Get-ChildItem -Path $g -ErrorAction SilentlyContinue)) { $cmds.Add(@($f.FullName, '/uninstall')) }
            }
            $seen = @{}
            $ran = 0
            foreach ($c in $cmds) {
                $key = ([string]$c[0]).ToLower()
                if ($seen.ContainsKey($key)) { continue }
                $seen[$key] = $true; $ran++
                L INFO "OneDrive uninstall command: $($c[0]) $($c[1])"
                try { Invoke-Proc $c[0] $c[1] '' 20 65 'Uninstalling OneDrive' 20; L INFO "OneDrive uninstaller exit code: $($global:LastExitCode2)" }
                catch { L WARNING "OneDrive uninstall failed: $($_.Exception.Message)" }
            }
            if ($ran -eq 0) { L INFO "No OneDrive uninstaller found (OneDrive absent or already removed)" }

            # If OneDrive is still present: uninstall via winget
            $present = { @(@("$env:LOCALAPPDATA\Microsoft\OneDrive\OneDrive.exe", "$env:ProgramFiles\Microsoft OneDrive\OneDrive.exe", "${env:ProgramFiles(x86)}\Microsoft OneDrive\OneDrive.exe") | Where-Object { Test-Path -LiteralPath $_ }) }
            if ((& $present).Count -gt 0) {
                $w = Get-WingetPath
                if ($w) {
                    P 66 "winget uninstall OneDrive"
                    try { Invoke-Proc $w 'uninstall --id Microsoft.OneDrive --exact --silent --accept-source-agreements --disable-interactivity' '' 66 82 'winget uninstall OneDrive' 25; L INFO "winget uninstall OneDrive exit code: $($global:LastExitCode2)" }
                    catch { L WARNING "winget uninstall OneDrive failed: $($_.Exception.Message)" }
                }
            }

            P 85 "Cleaning leftovers"
            foreach ($d in "$env:LOCALAPPDATA\Microsoft\OneDrive", "$env:ProgramData\Microsoft OneDrive", "$env:SystemDrive\OneDriveTemp") {
                if (Test-Path -LiteralPath $d) { Remove-Item -LiteralPath $d -Recurse -Force -ErrorAction SilentlyContinue }
            }
            foreach ($c in 'Registry::HKEY_CLASSES_ROOT\CLSID\{018D5C66-4533-4307-9B53-224DE2ED1FE6}', 'Registry::HKEY_CLASSES_ROOT\Wow6432Node\CLSID\{018D5C66-4533-4307-9B53-224DE2ED1FE6}') {
                try { Set-Reg $c 'System.IsPinnedToNameSpaceTree' 0 } catch { }
            }
            P 95 "Verifying"
            Start-Sleep -Seconds 2
            $left = @(& $present)
            P 100 "Done"
            if ($left.Count -eq 0) { L SUCCESS "OneDrive uninstalled (your OneDrive folder was not deleted)" }
            else { L WARNING ("OneDrive is still present: " + ($left -join ', ') + " - uninstall it from Settings > Apps") }
        } catch { L ERROR "OneDrive failed: $($_.Exception.Message)" }
    } },

    # MSI Mode (NVIDIA adapters only, on the active control set)
    @{ Name = "MSI Mode (GPU)"; Script = {
        param($tempDir)
        try {
            P 0 "Detecting NVIDIA GPUs"
            $gpus = @(Get-PnpDevice -Class Display -ErrorAction SilentlyContinue | Where-Object { $_.InstanceId -match 'VEN_10DE' })
            if ($gpus.Count -eq 0) { P 100 "No NVIDIA GPU"; L SKIP "No NVIDIA display adapter (VEN_10DE) - MSI mode skipped"; return }
            $i = 0
            foreach ($gpu in $gpus) {
                $id = $gpu.InstanceId
                $path = "HKLM:\SYSTEM\CurrentControlSet\Enum\$id\Device Parameters\Interrupt Management\MessageSignaledInterruptProperties"
                Set-Reg $path 'MSISupported' 1
                L INFO "MSI enabled for: $id"
                $i++
                P ([int](100 * $i / $gpus.Count)) "GPU $i/$($gpus.Count)"
            }
            P 100 "Done"
            L SUCCESS "MSI Mode applied ($($gpus.Count) NVIDIA adapter(s))"
        } catch { L ERROR "MSI Mode failed: $($_.Exception.Message)" }
    } },

    # Gaming power plan
    @{ Name = "Power Plan - Gaming (Ultimate Performance)"; Script = {
        param($tempDir)
        try {
            $name = "Gaming - Ultimate Performance"
            $guidRx = '([0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12})'

            # Plan already created by a previous run? Reuse it.
            P 0 "Looking for existing plan"
            $guid = $null
            $list = (Invoke-Native powercfg.exe @('/list')).Out
            foreach ($l in ($list -split "`r?`n")) {
                if ($l -match [regex]::Escape($name) -and $l -match $guidRx) { $guid = $Matches[1]; break }
            }

            # Otherwise: duplicate Ultimate Performance (or High Performance if unavailable)
            if (-not $guid) {
                P 10 "Creating power plan"
                foreach ($base in @('e9a42b02-d5df-448d-aa00-03f14749eb61', '8c5e7fda-e8bf-4a96-9a85-a6e23a8c635c')) {
                    $r = Invoke-Native powercfg.exe @('-duplicatescheme', $base)
                    if ($r.Code -eq 0 -and $r.Out -match $guidRx) {
                        $guid = $Matches[1]
                        L INFO "Plan created from base scheme $base"
                        break
                    }
                }
                if (-not $guid) { throw "Unable to create a power plan (powercfg failed)" }
                Invoke-Native powercfg.exe @('-changename', $guid, $name, 'Maximum performance plan for gaming') | Out-Null
                Add-Changed
            }

            # Settings (powercfg aliases, GUID when no alias): subgroup, setting, value, label
            # i7 13700K (hybrid P/E cores): CPU min 5% so idle cores clock down, core parking left at the
            # Ultimate Performance default (no forcing), boost aggressive, no link/USB/disk power saving, no sleep on AC.
            $settings = @(
                @('SUB_PROCESSOR', 'PROCTHROTTLEMIN', 5,   'CPU minimum state 5%'),
                @('SUB_PROCESSOR', 'PROCTHROTTLEMAX', 100, 'CPU maximum state 100%'),
                @('SUB_PROCESSOR', 'PERFBOOSTMODE',   2,   'CPU boost mode: aggressive'),
                @('SUB_PROCESSOR', 'PERFEPP',         0,   'CPU energy performance preference: performance'),
                @('SUB_PROCESSOR', 'PERFBOOSTPOL',    100, 'CPU boost policy 100%'),
                @('SUB_PROCESSOR', 'SYSCOOLPOL',      1,   'Cooling policy: active'),
                @('SUB_PCIEXPRESS', 'ASPM',           0,   'PCIe link state power management: off'),
                @('2a737441-1930-4402-8d77-b2bebba308a3', '48e6b7a6-50f5-4782-a5d4-53bb8f07e226', 0, 'USB selective suspend: disabled'),
                @('2a737441-1930-4402-8d77-b2bebba308a3', 'd4e98f31-5ffe-4ce1-be31-1b38b384c009', 0, 'USB 3 link power management: off'),
                @('SUB_DISK', 'DISKIDLE',             0,   'Hard disk never turns off'),
                @('SUB_SLEEP', 'STANDBYIDLE',         0,   'Sleep: never'),
                @('SUB_SLEEP', 'HYBRIDSLEEP',         0,   'Hybrid sleep: off'),
                @('19cbb8fa-5279-450e-9fac-8a3d5fedd0c1', '12bbebe6-58d6-4636-95bb-3217ef867c1a', 0, 'Wireless adapter: max performance')
            )
            # Current AC/DC values: the last two hex values of "powercfg /q" (language-independent)
            function Get-PowerValue {
                param($Plan, $Sub, $Setting)
                $q = Invoke-Native powercfg.exe @('/q', $Plan, $Sub, $Setting)
                if ($q.Code -ne 0) { return $null }
                $hex = @([regex]::Matches($q.Out, '0x([0-9a-fA-F]{8})') | ForEach-Object { [Convert]::ToInt64($_.Groups[1].Value, 16) })
                if ($hex.Count -lt 2) { return $null }
                return @($hex[$hex.Count - 2], $hex[$hex.Count - 1])
            }
            $laptop = Test-Laptop
            if ($laptop) { L INFO "Laptop detected: battery (DC) values left at their defaults, only plugged-in (AC) values are applied" }
            $planChanged = 0; $planSame = 0
            $i = 0
            foreach ($s in $settings) {
                $i++
                P (15 + [int](75 * $i / $settings.Count)) $s[3]
                $cur = Get-PowerValue $guid $s[0] $s[1]
                if ($null -eq $cur) { L INFO "Setting not supported on this PC (skipped): $($s[3])"; continue }
                $needAc = ($cur[0] -ne $s[2]); $needDc = ((-not $laptop) -and $cur[1] -ne $s[2])
                if (-not $needAc -and -not $needDc) { $planSame++; continue }
                $ac = if ($needAc) { Invoke-Native powercfg.exe @('-setacvalueindex', $guid, $s[0], $s[1], "$($s[2])") } else { [pscustomobject]@{ Code = 0 } }
                $dc = if ($needDc) { Invoke-Native powercfg.exe @('-setdcvalueindex', $guid, $s[0], $s[1], "$($s[2])") } else { [pscustomobject]@{ Code = 0 } }
                if ($ac.Code -ne 0 -or $dc.Code -ne 0) { L WARNING "Could not apply: $($s[3])" }
                else { $planChanged++; L INFO "Applied: $($s[3])" }
            }
            Add-Changed $planChanged; Add-Same $planSame

            # Activate (also re-applied when a value of the active plan changed, so it takes effect now)
            P 92 "Activating plan"
            $active = (Invoke-Native powercfg.exe @('/getactivescheme')).Out
            if ($active -match $guidRx -and $Matches[1] -ieq $guid -and $planChanged -eq 0) { Add-Same }
            else {
                $act = Invoke-Native powercfg.exe @('-setactive', $guid)
                if ($act.Code -ne 0) { throw "powercfg -setactive failed: $($act.Out.Trim())" }
                Add-Changed
            }

            # Delete all other plans (never the active one: ours is active at this point)
            P 94 "Removing other power plans"
            $active = (Invoke-Native powercfg.exe @('/getactivescheme')).Out
            $activeGuid = if ($active -match $guidRx) { $Matches[1] } else { $guid }
            $list = (Invoke-Native powercfg.exe @('/list')).Out
            $others = @()
            foreach ($l in ($list -split "`r?`n")) {
                if ($l -match $guidRx -and $Matches[1] -ine $guid -and $Matches[1] -ine $activeGuid) { $others += $Matches[1] }
            }
            if ($others.Count -eq 0) { Add-Same }
            $k = 0
            foreach ($o in $others) {
                $k++
                P (94 + [int](6 * $k / $others.Count)) "Deleting plan $k/$($others.Count)"
                $d = Invoke-Native powercfg.exe @('-delete', $o)
                if ($d.Code -eq 0) { Add-Changed; L INFO "Deleted power plan: $o" }
                else { L WARNING "Could not delete power plan $o : $($d.Out.Trim())" }
            }
            P 100 "Done"
            if ($global:CW_Changed -eq 0) { L SUCCESS "Power plan '$name' already applied ($guid) - nothing to change" }
            else { L SUCCESS "Power plan '$name' active ($guid): $planChanged setting(s) changed, $planSame already set, $($others.Count) other plan(s) removed" }
        } catch { L ERROR "Power plan failed: $($_.Exception.Message)" }
    } },

    # FULL BLACK THEME: true black everywhere (apps, system, taskbar, Start, sign-in)
    @{ Name = "Theme Black (Full Dark Everywhere)"; Script = {
        param($tempDir)
        try {
            # CAUSE of the blue taskbar: Windows uses AccentPalette, which overrides AccentColorMenu / StartColorMenu.
            # So write the full palette (light grey for links/hover, black for backgrounds) + the DWM colors.
            $accent   = 0x1F000000
            $accentIn = 0x1F202020
            $palette  = [byte[]](0xC8,0xC8,0xC8,0x1F, 0xC8,0xC8,0xC8,0x1F, 0xC8,0xC8,0xC8,0x1F, 0xC8,0xC8,0xC8,0x1F,
                                 0x00,0x00,0x00,0x00, 0x00,0x00,0x00,0x00, 0x00,0x00,0x00,0x00, 0x00,0x00,0x00,0x00)
            $items = @()
            # Current user + .DEFAULT profile (sign-in screen)
            foreach ($root in 'HKCU:\SOFTWARE\Microsoft\Windows', 'Registry::HKEY_USERS\.DEFAULT\SOFTWARE\Microsoft\Windows') {
                $pers = "$root\CurrentVersion\Themes\Personalize"
                $acc  = "$root\CurrentVersion\Explorer\Accent"
                $dwm  = "$root\DWM"
                $items += ,@($pers, 'AppsUseLightTheme', 0)
                $items += ,@($pers, 'SystemUsesLightTheme', 0)
                $items += ,@($pers, 'EnableTransparency', 0)
                $items += ,@($pers, 'EnabledBlurBehind', 0)
                $items += ,@($pers, 'ColorPrevalence', 1)              # accent color on Start + taskbar (= black)
                $items += ,@($acc, 'AccentColorMenu', $accent)
                $items += ,@($acc, 'StartColorMenu', $accentIn)
                $items += ,@($acc, 'AccentPalette', $palette, 'Binary')
                $items += ,@($dwm, 'ColorPrevalence', 0)               # no color on title bars
                $items += ,@($dwm, 'AccentColor', $accent)
                $items += ,@($dwm, 'AccentColorInactive', $accentIn)
            }
            # Sign-in / lock screen / Ctrl+Alt+Del in black
            $items += ,@('HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon', 'Background', '0 0 0', 'String')
            $items += ,@('HKLM:\SOFTWARE\Policies\Microsoft\Windows\System', 'DisableAcrylicBackgroundOnLogon', 1)
            $items += ,@('HKLM:\SOFTWARE\Policies\Microsoft\Windows\System', 'DisableLogonBackgroundImage', 1)
            $items += ,@('HKLM:\SOFTWARE\Policies\Microsoft\Windows\Personalization', 'PersonalColors_Background', '#000000', 'String')
            $items += ,@('HKLM:\SOFTWARE\Policies\Microsoft\Windows\Personalization', 'NoLockScreen', 1)
            # Solid black wallpaper
            $items += ,@('HKCU:\Control Panel\Colors', 'Background', '0 0 0', 'String')
            $items += ,@('HKCU:\Control Panel\Desktop', 'Wallpaper', '', 'String')
            $items += ,@('HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Wallpapers', 'BackgroundType', 1)

            $i = 0
            foreach ($it in $items) {
                $i++
                $type = if ($it.Count -gt 3) { $it[3] } else { 'DWord' }
                try { Set-Reg $it[0] $it[1] $it[2] $type }
                catch { L WARNING "Not applied: $($it[1]) ($($_.Exception.Message.Split("`n")[0]))" }
                P ([int](80 * $i / $items.Count)) "Setting $i/$($items.Count)"
            }

            # Apply immediately: black background + "theme changed" notification to all windows
            P 85 "Applying black wallpaper"
            try {
                Initialize-Native
                [CleanWin.Native]::SystemParametersInfo(20, 0, [string]'', 3) | Out-Null     # SPI_SETDESKWALLPAPER (empty = solid color)
                P 92 "Broadcasting theme change"
                $r = [UIntPtr]::Zero
                [CleanWin.Native]::SendMessageTimeout([IntPtr]0xFFFF, 0x1A, [UIntPtr]::Zero, 'ImmersiveColorSet', 2, 5000, [ref]$r) | Out-Null
                [CleanWin.Native]::SendMessageTimeout([IntPtr]0xFFFF, 0x1A, [UIntPtr]::Zero, 'WindowsThemeElement', 2, 5000, [ref]$r) | Out-Null
            } catch { L INFO "Immediate refresh unavailable - the theme will fully apply after Explorer restart / sign-out" }

            P 100 "Done"
            L SUCCESS "Full black theme applied (taskbar/Start accent palette rewritten, logon + lock screen black). Sign out or reboot for 100% of the changes"
        } catch { L ERROR "Theme failed: $($_.Exception.Message)" }
    } },

    # WINDOWS GAMING PERFORMANCE: animations off (applied live) + game settings
    @{ Name = "Windows Performance (Gaming + No Animations)"; Script = {
        param($tempDir)
        try {
            # ---- 1) ANIMATIONS: applied directly through the Windows API (immediate effect, no sign-out) ----
            P 0 "Disabling all animations"
            Initialize-Native
            $off = @(
                0x103F,   # SPI_SETUIEFFECTS (master switch for effects)
                0x1043,   # SPI_SETCLIENTAREAANIMATION  (Windows 11 "Animation effects")
                0x1003,   # animated menus
                0x1005,   # animated combo boxes
                0x1007,   # smooth list scrolling
                0x1013,   # menu fade
                0x1015,   # selection fade
                0x1017,   # animated tooltips
                0x1019,   # tooltip fade
                0x101B,   # cursor shadow
                0x1009    # gradient title bars
            )
            $n = 0
            foreach ($a in $off) {
                $n++
                try { [CleanWin.Native]::SystemParametersInfo([uint32]$a, 0, [IntPtr]::Zero, 3) | Out-Null } catch { }
                P ([int](20 * $n / $off.Count)) "Animation setting $n/$($off.Count)"
            }
            # Minimize / maximize windows without animation
            $ai = New-Object CleanWin.Native+ANIMATIONINFO
            $ai.cbSize = 8; $ai.iMinAnimate = 0
            [CleanWin.Native]::SystemParametersInfo(0x49, 8, [ref]$ai, 3) | Out-Null
            # Smoothed text (ClearType) kept for readability
            [CleanWin.Native]::SystemParametersInfo(0x4B, 1, [IntPtr]::Zero, 3) | Out-Null
            [CleanWin.Native]::SystemParametersInfo(0x200B, 0, [IntPtr]2, 3) | Out-Null
            L INFO "Animations disabled via SystemParametersInfo (immediate)"

            # ---- 2) REGISTRY: visual effects, Explorer, gaming ----
            $adv = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced'
            $cdm = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager'
            $mm  = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Multimedia\SystemProfile'
            $items = @(
                # Visual effects: custom = everything off except smoothed fonts, thumbnails and shadows (readability on black)
                @('HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\VisualEffects', 'VisualFXSetting', 3),
                @('HKCU:\Control Panel\Desktop', 'MenuShowDelay', '0', 'String'),
                @('HKCU:\Control Panel\Desktop', 'FontSmoothing', '2', 'String'),
                @('HKCU:\Control Panel\Desktop\WindowMetrics', 'MinAnimate', '0', 'String'),
                @($adv, 'TaskbarAnimations', 0),
                @($adv, 'ListviewAlphaSelect', 0),
                @($adv, 'ListviewShadow', 0),
                @('HKCU:\Software\Microsoft\Windows\DWM', 'EnableAeroPeek', 0),
                @('HKCU:\Software\Microsoft\Windows\DWM', 'AlwaysHibernateThumbnails', 0),
                @('HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Serialize', 'StartupDelayInMSec', 0),
                # Ads / suggestions / automatic app reinstall
                @($cdm, 'ContentDeliveryAllowed', 0),
                @($cdm, 'OemPreInstalledAppsEnabled', 0),
                @($cdm, 'PreInstalledAppsEnabled', 0),
                @($cdm, 'PreInstalledAppsEverEnabled', 0),
                @($cdm, 'SilentInstalledAppsEnabled', 0),
                @($cdm, 'SystemPaneSuggestionsEnabled', 0),
                @($cdm, 'SoftLandingEnabled', 0),
                @($cdm, 'FeatureManagementEnabled', 0),
                @($cdm, 'RotatingLockScreenEnabled', 0),
                @($cdm, 'RotatingLockScreenOverlayEnabled', 0),
                @($cdm, 'SubscribedContent-338387Enabled', 0),
                @($cdm, 'SubscribedContent-338388Enabled', 0),
                @($cdm, 'SubscribedContent-338389Enabled', 0),
                @($cdm, 'SubscribedContent-353694Enabled', 0),
                @($cdm, 'SubscribedContent-353696Enabled', 0),
                @($cdm, 'SubscribedContent-338393Enabled', 0),
                # Gaming: Game Mode, no background apps, multimedia/game priority, GPU scheduling
                @('HKCU:\Software\Microsoft\GameBar', 'AutoGameModeEnabled', 1),
                @('HKCU:\Software\Microsoft\GameBar', 'AllowAutoGameMode', 1),
                @('HKCU:\Software\Microsoft\Windows\CurrentVersion\BackgroundAccessApplications', 'GlobalUserDisabled', 1),
                @('HKLM:\SOFTWARE\Policies\Microsoft\Windows\AppPrivacy', 'LetAppsRunInBackground', 2),
                @($mm, 'NetworkThrottlingIndex', -1),
                @($mm, 'SystemResponsiveness', 0),
                @("$mm\Tasks\Games", 'GPU Priority', 8),
                @("$mm\Tasks\Games", 'Priority', 6),
                @("$mm\Tasks\Games", 'Scheduling Category', 'High', 'String'),
                @("$mm\Tasks\Games", 'SFIO Priority', 'High', 'String'),
                @('HKLM:\SYSTEM\CurrentControlSet\Control\GraphicsDrivers', 'HwSchMode', 2),
                @('HKLM:\SYSTEM\CurrentControlSet\Control\Power\PowerThrottling', 'PowerThrottlingOff', 1),
                # Foreground priority: short, variable quanta with foreground boost (0x26 = 38) - the active game gets more CPU time
                @('HKLM:\SYSTEM\CurrentControlSet\Control\PriorityControl', 'Win32PrioritySeparation', 38),
                # Fast Startup off (every boot is a real cold boot: fresh drivers and memory). Hibernation itself is handled below
                @('HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Power', 'HiberbootEnabled', 0),
                @('HKCU:\Software\Microsoft\DirectX\UserGpuPreferences', 'DirectXUserGlobalSettings', 'SwapEffectUpgradeEnable=1;VRROptimizeEnable=0;', 'String'),
                # No Sticky Keys popups in game (mouse settings: "Mouse Optimization" task)
                @('HKCU:\Control Panel\Accessibility\StickyKeys', 'Flags', '506', 'String'),
                @('HKCU:\Control Panel\Accessibility\Keyboard Response', 'Flags', '122', 'String'),
                @('HKCU:\Control Panel\Accessibility\ToggleKeys', 'Flags', '58', 'String'),
                # Fewer background processes: minimal telemetry + error reporting off
                @('HKLM:\SOFTWARE\Policies\Microsoft\Windows\DataCollection', 'AllowTelemetry', 0),
                @('HKLM:\SOFTWARE\Microsoft\Windows\Windows Error Reporting', 'Disabled', 1)
            )
            $i = 0
            foreach ($it in $items) {
                $i++
                $type = if ($it.Count -gt 3) { $it[3] } else { 'DWord' }
                try { Set-Reg $it[0] $it[1] $it[2] $type }
                catch { L INFO "Skipped (protected or unavailable): $($it[1])" }
                P (20 + [int](55 * $i / $items.Count)) "Setting $i/$($items.Count)"
            }

            # ---- 3) SERVICES + FILE SYSTEM ----
            P 78 "Disabling telemetry services"
            foreach ($svc in 'DiagTrack', 'dmwappushservice') {
                $k = "HKLM:\SYSTEM\CurrentControlSet\Services\$svc"
                if (Test-Path -LiteralPath $k) {
                    Stop-Service -Name $svc -Force -ErrorAction SilentlyContinue
                    try { Set-Reg $k 'Start' 4; L INFO "Service disabled: $svc" } catch { L INFO "Could not disable $svc" }
                }
            }
            P 88 "Hibernation off / NTFS last-access off"
            if (Test-Laptop) { L INFO "Laptop detected: hibernation left enabled" }
            else {
                $h = Invoke-Native powercfg.exe @('/hibernate', 'off')
                if ($h.Code -eq 0) { L INFO "Hibernation + Fast Startup disabled (frees hiberfil.sys)" } else { L INFO "Hibernation unchanged" }
            }
            $f = Invoke-Native fsutil.exe @('behavior', 'set', 'disablelastaccess', '1')
            if ($f.Code -eq 0) { L INFO "NTFS last access time updates disabled" }

            P 100 "Done"
            L SUCCESS "Windows performance applied: animations OFF (live), Game Mode, GPU scheduling, MMCSS, foreground priority, Fast Startup off, no telemetry. Reboot recommended"
        } catch { L ERROR "Performance failed: $($_.Exception.Message)" }
    } },

    # Mouse: acceleration (Enhance pointer precision) OFF, 1:1 speed, applied live
    @{ Name = "Mouse Optimization (no acceleration, 1:1)"; Script = {
        param($tempDir)
        try {
            P 5 "Preparing mouse API"
            if (-not ('CleanWin.Mouse' -as [type])) {
                $msig = @(
                    '[DllImport("user32.dll", SetLastError=true)] public static extern bool SystemParametersInfo(uint a, uint b, int[] c, uint d);',
                    '[DllImport("user32.dll", SetLastError=true)] public static extern bool SystemParametersInfo(uint a, uint b, IntPtr c, uint d);'
                ) -join "`n"
                Add-Type -Namespace CleanWin -Name Mouse -MemberDefinition $msig
            }

            # ---- 1) REGISTRY (user + sign-in screen) ----
            P 15 "Writing mouse settings"
            $vals = @(
                @('MouseSpeed', '0'),            # Enhance pointer precision: off
                @('MouseThreshold1', '0'),
                @('MouseThreshold2', '0'),
                @('MouseSensitivity', '10'),     # pointer speed 6/11 = 1:1 (no scaling factor)
                @('MouseTrails', '0'),           # no pointer trails
                @('SnapToDefaultButton', '0'),   # no automatic snap to the default button
                @('MouseHoverTime', '400')
            )
            foreach ($root in 'HKCU:\Control Panel\Mouse', 'Registry::HKEY_USERS\.DEFAULT\Control Panel\Mouse') {
                foreach ($v in $vals) {
                    try { Set-Reg $root $v[0] $v[1] 'String' } catch { L INFO "Skipped: $root $($v[0])" }
                }
            }
            L INFO "Mouse registry: MouseSpeed=0, Threshold1/2=0, MouseSensitivity=10 (1:1), trails off, snap-to-button off"

            # ---- 2) APPLY IMMEDIATELY (no reboot) ----
            P 50 "Applying live (SystemParametersInfo)"
            $ok = $true
            if (-not [CleanWin.Mouse]::SystemParametersInfo(0x0004, 0, [int[]]@(0, 0, 0), 3)) { $ok = $false }   # SPI_SETMOUSE : thresholds 0/0, acceleration 0
            if (-not [CleanWin.Mouse]::SystemParametersInfo(0x0071, 0, [IntPtr]10, 3)) { $ok = $false }           # SPI_SETMOUSESPEED : 10
            [void][CleanWin.Mouse]::SystemParametersInfo(0x005D, 0, [IntPtr]::Zero, 3)                             # SPI_SETMOUSETRAILS : off
            [void][CleanWin.Mouse]::SystemParametersInfo(0x0060, 0, [IntPtr]::Zero, 3)                             # SPI_SETSNAPTODEFBUTTON : off
            if ($ok) { L INFO "Mouse acceleration disabled live" } else { L WARNING "Live apply failed - settings take effect after sign out / reboot" }

            # ---- 3) Mouse curve: linear (neutralizes old custom curves) ----
            P 75 "Resetting mouse curves"
            foreach ($root in 'HKCU:\Control Panel\Mouse', 'Registry::HKEY_USERS\.DEFAULT\Control Panel\Mouse') {
                foreach ($c in 'SmoothMouseXCurve', 'SmoothMouseYCurve') {
                    try { Remove-ItemProperty -LiteralPath $root -Name $c -ErrorAction SilentlyContinue } catch { }
                }
            }

            P 100 "Done"
            L SUCCESS "Mouse optimized: pointer acceleration OFF, speed 1:1 (6/11), trails off. Games using raw input are unaffected by Windows settings anyway"
        } catch { L ERROR "Mouse optimization failed: $($_.Exception.Message)" }
    } },

    # Windows Explorer: "This PC" + no history
    @{ Name = "Explorer Optimization (This PC + no history)"; Script = {
        param($tempDir)
        try {
            $adv = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced'
            $exp = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer'
            $items = @(
                @($adv, 'LaunchTo', 1),                       # opens Explorer on "This PC"
                @($adv, 'HideFileExt', 0),                    # shows file extensions
                @($adv, 'ShowSyncProviderNotifications', 0),  # no OneDrive/Office ads
                @($adv, 'Start_TrackDocs', 0),
                @($exp, 'ShowRecent', 0),                     # no recent files in Quick Access
                @($exp, 'ShowFrequent', 0),                   # no frequent folders
                @($exp, 'ShowCloudFilesInQuickAccess', 0),
                @('HKCU:\Software\Microsoft\Windows\CurrentVersion\Policies\Explorer', 'NoRecentDocsHistory', 1),
                @('HKCU:\Software\Microsoft\Windows\CurrentVersion\Policies\Explorer', 'ClearRecentDocsOnExit', 1),
                @('HKCU:\Software\Microsoft\Windows\CurrentVersion\SearchSettings', 'IsDeviceSearchHistoryEnabled', 0),
                @('HKCU:\Software\Microsoft\Windows\CurrentVersion\SearchSettings', 'IsDynamicSearchBoxEnabled', 0)
            )
            $i = 0
            foreach ($it in $items) {
                $i++
                try { Set-Reg $it[0] $it[1] $it[2] }
                catch { L INFO "Skipped (protected or unavailable): $($it[1])" }
                P ([int](50 * $i / $items.Count)) "Setting $i/$($items.Count)"
            }

            # Clear existing history
            P 55 "Clearing recent files"
            foreach ($d in "$env:APPDATA\Microsoft\Windows\Recent") {
                if (Test-Path -LiteralPath $d) {
                    Get-ChildItem -LiteralPath $d -Force -ErrorAction SilentlyContinue | Remove-Item -Recurse -Force -ErrorAction SilentlyContinue
                }
            }
            P 75 "Clearing search / typed paths history"
            $keys = @(
                "$exp\TypedPaths", "$exp\WordWheelQuery", "$exp\RunMRU", "$exp\RecentDocs",
                "$exp\ComDlg32\OpenSavePidlMRU", "$exp\ComDlg32\LastVisitedPidlMRU"
            )
            $j = 0
            foreach ($k in $keys) { Remove-Key $k; $j++; P (75 + [int](25 * $j / $keys.Count)) "History $j/$($keys.Count)" }
            P 100 "Done"
            L SUCCESS "Explorer optimized: opens on This PC, history disabled and cleared"
        } catch { L ERROR "Explorer optimization failed: $($_.Exception.Message)" }
    } },

    # Edge + WebView2 : gaming optimization
    @{ Name = "Edge / WebView2 - Gaming Optimization"; Script = {
        param($tempDir)
        try {
            $edge = 'HKLM:\SOFTWARE\Policies\Microsoft\Edge'
            $items = @(
                # Edge: no background processes, efficiency mode, no bloat
                @($edge, 'StartupBoostEnabled', 0),
                @($edge, 'BackgroundModeEnabled', 0),
                @($edge, 'EfficiencyModeEnabled', 1),
                @($edge, 'SleepingTabsEnabled', 1),
                @($edge, 'HubsSidebarEnabled', 0),
                @($edge, 'EdgeShoppingAssistantEnabled', 0),
                @($edge, 'ShowRecommendationsEnabled', 0),
                @($edge, 'SpotlightExperiencesAndRecommendationsEnabled', 0),
                @($edge, 'NewTabPageContentEnabled', 0),
                @($edge, 'EdgeFollowEnabled', 0),
                @($edge, 'PersonalizationReportingEnabled', 0),
                @($edge, 'MetricsReportingEnabled', 0),
                @($edge, 'HideFirstRunExperience', 1)
            )
            $i = 0
            foreach ($it in $items) {
                $i++
                try { Set-Reg $it[0] $it[1] $it[2] }
                catch { L INFO "Skipped: $($it[1])" }
                P ([int](70 * $i / $items.Count)) "Policy $i/$($items.Count)"
            }

            # Remove Edge auto-launch at Windows startup
            P 75 "Removing Edge autostart entries"
            foreach ($run in 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run', 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run') {
                try {
                    $props = (Get-ItemProperty -LiteralPath $run -ErrorAction Stop).PSObject.Properties | Where-Object { $_.Name -like 'MicrosoftEdgeAutoLaunch*' }
                    foreach ($pr in $props) { Remove-ItemProperty -LiteralPath $run -Name $pr.Name -ErrorAction SilentlyContinue; L INFO "Removed autostart: $($pr.Name)" }
                } catch { }
            }
            # Prevent Edge from recreating its desktop shortcut (updates)
            try { Set-Reg 'HKLM:\SOFTWARE\Policies\Microsoft\EdgeUpdate' 'CreateDesktopShortcutDefault' 0 } catch { }

            # Remove Edge from the desktop
            P 80 "Unpinning Edge from desktop"
            $deskDirs = @([Environment]::GetFolderPath('Desktop'), [Environment]::GetFolderPath('CommonDesktopDirectory'))
            if ($env:OneDrive) { $deskDirs += (Join-Path $env:OneDrive 'Desktop') }
            foreach ($dd in ($deskDirs | Where-Object { $_ -and (Test-Path -LiteralPath $_) } | Select-Object -Unique)) {
                foreach ($lnk in @(Get-ChildItem -LiteralPath $dd -Filter '*.lnk' -Force -ErrorAction SilentlyContinue | Where-Object { $_.BaseName -like '*Microsoft Edge*' -or $_.BaseName -eq 'Edge' })) {
                    try { Remove-Item -LiteralPath $lnk.FullName -Force -ErrorAction Stop; L INFO "Removed desktop shortcut: $($lnk.FullName)" }
                    catch { L INFO "Could not remove: $($lnk.FullName)" }
                }
            }

            # Unpin Edge from the taskbar
            P 83 "Unpinning Edge from taskbar"
            $tbRemoved = $false
            try {
                $tbDir = Join-Path $env:APPDATA 'Microsoft\Internet Explorer\Quick Launch\User Pinned\TaskBar'
                if (Test-Path -LiteralPath $tbDir) {
                    foreach ($lnk in @(Get-ChildItem -LiteralPath $tbDir -Filter '*.lnk' -Force -ErrorAction SilentlyContinue | Where-Object { $_.BaseName -like '*Edge*' })) {
                        Remove-Item -LiteralPath $lnk.FullName -Force -ErrorAction SilentlyContinue
                        $tbRemoved = $true
                        L INFO "Removed taskbar pin: $($lnk.Name)"
                    }
                }
                # Shell method ("Unpin from taskbar" verb, English or French Windows) when available
                try {
                    $app = (New-Object -ComObject Shell.Application).NameSpace('shell:AppsFolder').Items() | Where-Object { $_.Name -eq 'Microsoft Edge' } | Select-Object -First 1
                    if ($app) {
                        $verb = $app.Verbs() | Where-Object { ($_.Name -replace '&','') -match 'Unpin from taskbar|taskbar.*(Unpin|Detach)|barre des t.ches.*(pingler)|pingler.*barre des t.ches' } | Select-Object -First 1
                        if ($verb) { $verb.DoIt(); $tbRemoved = $true }
                    }
                } catch { }
                if ($tbRemoved) {
                    # Restart Explorer to apply the unpin
                    Stop-Process -Name 'explorer' -Force -ErrorAction SilentlyContinue
                    Start-Sleep -Seconds 2
                    if (-not (Get-Process -Name 'explorer' -ErrorAction SilentlyContinue)) { Start-Process 'explorer.exe' }
                    L SUCCESS "Edge unpinned from taskbar"
                } else { L INFO "Edge was not pinned to the taskbar" }
            } catch { L INFO "Taskbar unpin skipped: $($_.Exception.Message)" }

            P 85 "Stopping Edge"
            Stop-Process -Name 'msedge' -Force -ErrorAction SilentlyContinue
            L INFO "WebView2 Runtime kept on purpose (required by Steam, launchers and Store apps)"
            P 100 "Done"
            L SUCCESS "Edge optimized for gaming (WebView2 kept intact)"
        } catch { L ERROR "Edge optimization failed: $($_.Exception.Message)" }
    } },

    # Microsoft Store : gaming optimization
    @{ Name = "Microsoft Store Optimization"; Script = {
        param($tempDir)
        try {
            P 0 "Closing Store"
            Stop-Process -Name 'WinStore.App' -Force -ErrorAction SilentlyContinue

            $store = 'HKLM:\SOFTWARE\Policies\Microsoft\WindowsStore'
            $bg    = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\BackgroundAccessApplications'
            $items = @(
                @($store, 'AutoDownload', 2),                  # no automatic Store app updates (no downloads while gaming)
                @($store, 'DisableOSUpgrade', 1),              # no Windows upgrade offers
                @('HKLM:\SOFTWARE\Policies\Microsoft\Windows\DeliveryOptimization', 'DODownloadMode', 0),   # direct downloads, no P2P sharing
                @('HKLM:\SOFTWARE\Policies\Microsoft\Windows\AdvertisingInfo', 'DisabledByGroupPolicy', 1),
                @('HKCU:\Software\Microsoft\Windows\CurrentVersion\AdvertisingInfo', 'Enabled', 0),
                @("$bg\Microsoft.WindowsStore_8wekyb3d8bbwe", 'Disabled', 1),          # the Store no longer runs in the background
                @("$bg\Microsoft.WindowsStore_8wekyb3d8bbwe", 'DisabledByUser', 1),
                @("$bg\Microsoft.StorePurchaseApp_8wekyb3d8bbwe", 'Disabled', 1),
                @("$bg\Microsoft.StorePurchaseApp_8wekyb3d8bbwe", 'DisabledByUser', 1)
            )
            $i = 0
            foreach ($it in $items) {
                $i++
                try { Set-Reg $it[0] $it[1] $it[2] }
                catch { L INFO "Skipped: $($it[1])" }
                P (5 + [int](55 * $i / $items.Count)) "Setting $i/$($items.Count)"
            }

            # Clear the Store cache (regenerated automatically, avoids slowness / failed downloads)
            P 65 "Clearing Store cache"
            foreach ($d in "$env:LOCALAPPDATA\Packages\Microsoft.WindowsStore_8wekyb3d8bbwe\LocalCache", "$env:LOCALAPPDATA\Packages\Microsoft.WindowsStore_8wekyb3d8bbwe\TempState") {
                if (Test-Path -LiteralPath $d) {
                    Get-ChildItem -LiteralPath $d -Force -ErrorAction SilentlyContinue | Remove-Item -Recurse -Force -ErrorAction SilentlyContinue
                }
            }
            L INFO "Store cache cleared"

            P 85 "Stopping idle Store services"
            Stop-Service -Name 'InstallService' -Force -ErrorAction SilentlyContinue
            P 100 "Done"
            L SUCCESS "Microsoft Store optimized (no auto-updates, no background activity, no P2P, cache cleared)"
        } catch { L ERROR "Store optimization failed: $($_.Exception.Message)" }
    } },

    # Windows Defender : gaming performance, antivirus protection only
    @{ Name = "Windows Defender - Gaming Performance (antivirus only)"; Script = {
        param($tempDir)
        try {
            P 0 "Checking antivirus products"
            $others = @(Get-ThirdPartyAV)
            if ($others.Count -gt 0) { L WARNING "Other antivirus registered: $($others -join ', ') (Defender settings below still apply)" }

            # ---- 1) Engine: light scans, never while gaming; real-time protection KEPT ----
            $settings = @(
                @('ScanAvgCPULoadFactor', 10),            # scans limited to 10% CPU (default 50)
                @('EnableLowCpuPriority', $true),
                @('ScanOnlyIfIdleEnabled', $true),
                @('DisableCatchupFullScan', $true),
                @('DisableCatchupQuickScan', $true),
                @('ScanScheduleDay', 8),                  # 8 = never run a scheduled scan (manual scan still possible)
                @('DisableRemovableDriveScanning', $true),
                @('DisableEmailScanning', $true),
                @('DisableScanningNetworkFiles', $true),
                @('SubmitSamplesConsent', 2),             # no automatic sample submission
                @('EnableControlledFolderAccess', 0),     # does not block games from writing to Documents
                @('EnableNetworkProtection', 0)
            )
            $mpPref = $null
            try { $mpPref = Get-MpPreference -ErrorAction Stop } catch { }
            $i = 0
            foreach ($s in $settings) {
                $i++
                if ($mpPref -and $null -ne $mpPref.($s[0]) -and [string]$mpPref.($s[0]) -eq [string]$s[1]) { Add-Same; P (5 + [int](40 * $i / $settings.Count)) "Defender setting $i/$($settings.Count)"; continue }
                try { $h = @{ $s[0] = $s[1] }; Set-MpPreference @h -ErrorAction Stop; Add-Changed; L INFO "Defender: $($s[0]) = $($s[1])" }
                catch { L INFO "Defender setting not applied ($($s[0])) - Tamper Protection or unsupported" }
                P (5 + [int](40 * $i / $settings.Count)) "Defender setting $i/$($settings.Count)"
            }

            # ---- 2) Exclusions: game libraries (less stutter when writing / loading) ----
            P 48 "Game folder exclusions"
            $gamePaths = @("${env:ProgramFiles(x86)}\Steam\steamapps", 'C:\Battlestate Games')
            Add-DefExclusion -Paths $gamePaths
            # SpotX is no longer installed: remove old Spotify exclusions if they exist
            foreach ($old in "$env:APPDATA\Spotify", "$env:LOCALAPPDATA\Spotify", "$env:TEMP\SpotX_Temp") {
                try { Remove-MpPreference -ExclusionPath $old -ErrorAction Stop } catch { }
            }
            try { Remove-MpPreference -ExclusionProcess 'Spotify.exe' -ErrorAction Stop } catch { }

            # ---- 3) Non-antivirus security features: turned off for gaming ----
            P 55 "Disabling non-antivirus protections"
            $items = @(
                @('HKLM:\SOFTWARE\Policies\Microsoft\Windows\System', 'EnableSmartScreen', 0),                                  # SmartScreen for apps / files
                @('HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer', 'SmartScreenEnabled', 'Off', 'String'),
                @('HKLM:\SYSTEM\CurrentControlSet\Control\CI\Policy', 'VerifiedAndReputablePolicyState', 0),                     # Smart App Control OFF
                @('HKLM:\SYSTEM\CurrentControlSet\Control\DeviceGuard\Scenarios\HypervisorEnforcedCodeIntegrity', 'Enabled', 0), # Memory integrity (HVCI) OFF = more FPS
                @('HKLM:\SOFTWARE\Policies\Microsoft\Windows\DeviceGuard', 'EnableVirtualizationBasedSecurity', 0),             # VBS OFF
                @('HKLM:\SOFTWARE\Microsoft\Windows Defender Security Center\Notifications', 'DisableNotifications', 1),
                @('HKLM:\SOFTWARE\Microsoft\Windows Defender Security Center\Notifications', 'DisableEnhancedNotifications', 1),
                @('HKLM:\SOFTWARE\Policies\Microsoft\Windows Defender Security Center\Notifications', 'DisableNotifications', 1)
            )
            $j = 0
            foreach ($it in $items) {
                $j++
                $type = if ($it.Count -gt 3) { $it[3] } else { 'DWord' }
                try { Set-Reg $it[0] $it[1] $it[2] $type }
                catch { L INFO "Skipped (protected): $($it[1])" }
                P (55 + [int](35 * $j / $items.Count)) "Setting $j/$($items.Count)"
            }

            # ---- 4) Check: real-time protection must stay on ----
            P 92 "Verifying real-time protection"
            try {
                $st = Get-MpComputerStatus -ErrorAction Stop
                L INFO "Defender status: RealTimeProtection=$($st.RealTimeProtectionEnabled) AntivirusEnabled=$($st.AntivirusEnabled)"
            } catch { L INFO "Defender status unavailable" }
            P 100 "Done"
            L SUCCESS "Defender tuned for gaming (real-time antivirus kept, scans throttled, SmartScreen / Smart App Control / Memory Integrity off). Reboot required for VBS/HVCI"
        } catch { L ERROR "Defender config failed: $($_.Exception.Message)" }
    } },

    # Simple, clean Start menu
    @{ Name = "Start Menu - Simple & Clean"; Script = {
        param($tempDir)
        try {
            $adv = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced'
            $pol = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\Explorer'
            $pm  = 'HKLM:\SOFTWARE\Microsoft\PolicyManager\current\device\Start'
            $emptyPins = '{"pinnedList":[]}'
            $items = @(
                # Empty pinned list (stored by policy: requires a recent Windows 11 Pro/Enterprise)
                @($pol, 'ConfigureStartPins', $emptyPins, 'String'),
                @($pol, 'ConfigureStartPins_ProviderSet', 1),
                @($pol, 'ConfigureStartPinsJSON', $emptyPins, 'String'),
                @($pm,  'ConfigureStartPins', $emptyPins, 'String'),
                @($pm,  'ConfigureStartPins_ProviderSet', 1),
                # No "recently added", "most used" or Recommended section
                @($pol, 'HideRecentlyAddedApps', 1),
                @($pol, 'ShowOrHideMostUsedApps', 2),
                @($pol, 'HideRecommendedSection', 1),
                @($adv, 'Start_Layout', 1),
                @($adv, 'Start_TrackProgs', 0),
                @($adv, 'Start_TrackDocs', 0),
                @($adv, 'Start_IrisRecommendations', 0),
                @($adv, 'Start_AccountNotifications', 0),
                # No Bing web search in the Start menu
                @('HKCU:\Software\Microsoft\Windows\CurrentVersion\Search', 'BingSearchEnabled', 0),
                @('HKCU:\Software\Microsoft\Windows\CurrentVersion\Search', 'SearchboxTaskbarMode', 0),
                @('HKCU:\Software\Policies\Microsoft\Windows\Explorer', 'DisableSearchBoxSuggestions', 1),
                # Cleaner taskbar: Task View, Widgets, Chat
                @($adv, 'ShowTaskViewButton', 0),
                @($adv, 'TaskbarDa', 0),
                @($adv, 'TaskbarMn', 0),
                # All apps list: "List" view (0 = Category, 1 = Grid, 2 = List)
                @('HKCU:\Software\Microsoft\Windows\CurrentVersion\Start', 'AllAppsViewMode', 2),
                # Widgets + Weather disabled (policy + taskbar)
                @('HKLM:\SOFTWARE\Policies\Microsoft\Dsh', 'AllowNewsAndInterests', 0),
                @('HKLM:\SOFTWARE\Policies\Microsoft\Windows\Windows Feeds', 'EnableFeeds', 0),
                @('HKCU:\Software\Microsoft\Windows\CurrentVersion\Feeds', 'ShellFeedsTaskbarViewMode', 2),
                # Microsoft Store not pinned to the taskbar (policy: Windows will not re-pin it; the app itself stays installed)
                @($pol, 'NoPinningStoreToTaskbar', 1),
                @('HKCU:\Software\Policies\Microsoft\Windows\Explorer', 'NoPinningStoreToTaskbar', 1)
            )
            $c0 = $global:CW_Changed
            $i = 0
            foreach ($it in $items) {
                $i++
                $type = if ($it.Count -gt 3) { $it[3] } else { 'DWord' }
                try { Set-Reg $it[0] $it[1] $it[2] $type }
                catch { L INFO "Skipped (protected or unavailable): $($it[1])" }
                P ([int](30 * $i / $items.Count)) "Start menu setting $i/$($items.Count)"
            }
            $polChanged = $global:CW_Changed - $c0
            if ($polChanged -gt 0) { foreach ($pn in 'Widgets', 'WidgetService') { Stop-Process -Name $pn -Force -ErrorAction SilentlyContinue } }

            # Unpin Microsoft Store from the taskbar (checked: the "Unpin" verb only exists when it is pinned)
            P 32 "Unpinning Microsoft Store from taskbar"
            try {
                $store = (New-Object -ComObject Shell.Application).NameSpace('shell:AppsFolder').Items() | Where-Object { $_.Path -eq 'Microsoft.WindowsStore_8wekyb3d8bbwe!App' } | Select-Object -First 1
                $verb = $null
                if ($store) { $verb = $store.Verbs() | Where-Object { ($_.Name -replace '&','') -match 'Unpin from taskbar|taskbar.*(Unpin|Detach)|barre des t.ches.*(pingler)|pingler.*barre des t.ches' } | Select-Object -First 1 }
                if ($verb) {
                    $verb.DoIt()
                    Add-Changed
                    L SUCCESS "Microsoft Store unpinned from taskbar"
                } else { L INFO "Microsoft Store was not pinned to the taskbar" }
            } catch { L INFO "Microsoft Store taskbar unpin skipped: $($_.Exception.Message)" }

            # Unpin EVERYTHING (only once: marker HKCU:\Software\CleanWindows\StartPinsReset): delete the user's pin files;
            # with the "empty list" policy above, Windows regenerates them EMPTY (new users included).
            $marker = 'HKCU:\Software\CleanWindows'
            $done = $null
            try { $done = (Get-ItemProperty -LiteralPath $marker -Name 'StartPinsReset' -ErrorAction Stop).StartPinsReset } catch { }
            if ($done -eq 1) {
                Add-Same
                P 100 "Done"
                if ($polChanged -gt 0) { Stop-Process -Name 'StartMenuExperienceHost' -Force -ErrorAction SilentlyContinue; L SUCCESS "Start menu: $polChanged setting(s) updated (pins were already reset by a previous run - not touched)" }
                else { L SUCCESS "Start menu: already applied (pins already reset by a previous run)" }
                return
            }
            P 35 "Closing Start menu process"
            Stop-Process -Name 'StartMenuExperienceHost' -Force -ErrorAction SilentlyContinue
            Start-Sleep -Seconds 2
            $ls = "$env:LOCALAPPDATA\Packages\Microsoft.Windows.StartMenuExperienceHost_cw5n1h2txyewy\LocalState"
            $removed = 0
            P 50 "Deleting pinned layout files"
            foreach ($bin in 'start.bin', 'start2.bin') {
                $f = Join-Path $ls $bin
                if (Test-Path -LiteralPath $f) {
                    try { Remove-Item -LiteralPath $f -Force -ErrorAction Stop; $removed++; Add-Changed; L INFO "Deleted $bin" }
                    catch { L WARNING "Could not delete $bin : $($_.Exception.Message.Split("`n")[0])" }
                }
            }
            Set-Reg $marker 'StartPinsReset' 1
            P 75 "Restarting Start"
            Start-Sleep -Seconds 2
            Stop-Process -Name 'StartMenuExperienceHost' -Force -ErrorAction SilentlyContinue
            Start-Sleep -Seconds 2
            P 100 "Done"
            L SUCCESS "Start menu: all pins removed ($removed layout file(s) reset, empty pinned list enforced) - sign out / Explorer restart finalizes it"
        } catch { L ERROR "Start menu failed: $($_.Exception.Message)" }
    } },

    # Right-click on a taskbar app: "End task" option (Windows 11 23H2+)
    @{ Name = "Taskbar - End Task in right-click menu"; Script = {
        param($tempDir)
        try {
            P 30 "Enabling End Task"
            Set-Reg 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced\TaskbarDeveloperSettings' 'TaskbarEndTask' 1 'DWord'
            P 100 "Done"
            L SUCCESS "End Task enabled in the taskbar right-click menu (Windows 11 23H2+) - applied after the Explorer restart"
        } catch { L ERROR "End Task failed: $($_.Exception.Message)" }
    } },

    # ================= SOFTWARE INSTALLATION (one after another) =================
    # winget: older versions of the script removed it, make sure it is present
    @{ Name = "Ensure winget (App Installer)"; Script = {
        param($tempDir)
        try {
            $w = Get-WingetPath
            if ($w) { Add-Same; P 100 "Present"; L SUCCESS "winget available: $w"; return }

            P 5 "Registering App Installer"
            try { Add-AppxPackage -RegisterByFamilyName -MainPackage 'Microsoft.DesktopAppInstaller_8wekyb3d8bbwe' -ErrorAction Stop; Start-Sleep -Seconds 3 } catch { L INFO "App Installer is not staged for this user - downloading it" }
            $w = Get-WingetPath
            if ($w) { P 100 "Restored"; L SUCCESS "winget restored: $w"; return }

            # Download from Microsoft (aka.ms/getwinget) + official dependencies
            $vc    = Join-Path $tempDir 'VCLibs.x64.appx'
            $xaml  = Join-Path $tempDir 'UIXaml.x64.appx'
            $bundle = Join-Path $tempDir 'winget.msixbundle'
            P 10 "Downloading dependencies"
            Get-FileAny @('https://aka.ms/Microsoft.VCLibs.x64.14.00.Desktop.appx') $vc 10 25
            Get-FileAny @('https://github.com/microsoft/microsoft-ui-xaml/releases/download/v2.8.6/Microsoft.UI.Xaml.2.8.x64.appx') $xaml 25 40
            P 40 "Downloading App Installer"
            Get-FileAny @('https://aka.ms/getwinget') $bundle 40 75
            P 78 "Installing App Installer"
            Add-AppxPackage -Path $bundle -DependencyPath $vc, $xaml -ErrorAction Stop
            Start-Sleep -Seconds 3
            $w = Get-WingetPath
            if ($w) { P 100 "Done"; L SUCCESS "winget installed: $w" } else { throw "winget still not found after installation" }
        } catch { L ERROR "winget setup failed: $($_.Exception.Message)" }
    } },

    # Launcher Escape From Tarkov (BSG Launcher - official source)
    @{ Name = "Install Escape From Tarkov Launcher"; Script = {
        param($tempDir)
        try {
            $exe = 'C:\Battlestate Games\BsgLauncher\BsgLauncher.exe'
            if (Test-Path -LiteralPath $exe) { P 100 "Already installed"; Add-Same; L SUCCESS "BSG Launcher already installed - skipped"; return }
            $f = Join-Path $tempDir 'BsgLauncher_setup.exe'
            P 0 "Downloading"
            Get-FileAny @('https://launcher.escapefromtarkov.com/launcher/download') $f 0 45
            Invoke-Installer $f '/VERYSILENT /SUPPRESSMSGBOXES /NORESTART' 45 98
            Start-Sleep -Seconds 2
            Stop-Process -Name 'BsgLauncher' -Force -ErrorAction SilentlyContinue
            if (Test-Path -LiteralPath $exe) { L SUCCESS "BSG Launcher installed" }
            else { L WARNING "Installer finished but BsgLauncher.exe not found at the default path" }
        } catch { L ERROR "BSG Launcher failed: $($_.Exception.Message)" }
    } },

    # Steam (official Valve source)
    @{ Name = "Install Steam"; Script = {
        param($tempDir)
        try {
            $exe = "${env:ProgramFiles(x86)}\Steam\steam.exe"
            if (Test-Path -LiteralPath $exe) { P 100 "Already installed"; Add-Same; L SUCCESS "Steam already installed - skipped"; return }
            $f = Join-Path $tempDir 'SteamSetup.exe'
            P 0 "Downloading"
            Get-FileAny @('https://cdn.akamai.steamstatic.com/client/installer/SteamSetup.exe', 'https://cdn.cloudflare.steamstatic.com/client/installer/SteamSetup.exe') $f 0 45
            Invoke-Installer $f '/S' 45 98
            if (Test-Path -LiteralPath $exe) { L SUCCESS "Steam installed" }
            else { L WARNING "Installer finished but steam.exe not found at the default path" }
        } catch { L ERROR "Steam failed: $($_.Exception.Message)" }
    } },

    # VLC: winget (VideoLAN source) first, official VideoLAN installer (/S) as fallback
    @{ Name = "Install VLC"; Script = {
        param($tempDir)
        try {
            $vlc = "$env:ProgramFiles\VideoLAN\VLC\vlc.exe"
            if (Test-Path -LiteralPath $vlc) { P 100 "Already installed"; Add-Same; L SUCCESS "VLC already installed - skipped"; return }
            $done = $false
            try { P 5 "Installing VLC (winget)"; Install-Winget 'VideoLAN.VLC' 'winget' 5 95; $done = $true }
            catch { L INFO "winget VLC install failed ($($_.Exception.Message)) - trying the official VideoLAN installer" }
            if (-not $done) {
                P 5 "Looking up latest VLC"
                $listing = 'https://get.videolan.org/vlc/last/win64/'
                $html = (Invoke-WebRequest -Uri $listing -UseBasicParsing -ErrorAction Stop).Content
                $m = [regex]::Match($html, 'vlc-[\d\.]+-win64\.exe')
                if (-not $m.Success) { throw "installer name not found in the VideoLAN listing" }
                $f = Join-Path $tempDir $m.Value
                Get-FileAny @(($listing + $m.Value)) $f 5 50
                Invoke-Installer $f '/S' 50 98
            }
            if (Test-Path -LiteralPath $vlc) { L SUCCESS "VLC installed" } else { L WARNING "VLC installer finished but vlc.exe not found at the default path" }
        } catch { L ERROR "VLC failed: $($_.Exception.Message)" }
    } },

    # Plex (Plex desktop app, via winget). For Plex Media Server: replace the id with Plex.PlexMediaServer
    @{ Name = "Install Plex"; Script = {
        param($tempDir)
        try {
            $plexId = 'Plex.Plex'
            P 2 "Checking if Plex is installed"
            if (Test-AppInstalled -NameRx '^Plex( \(|$| [0-9])|^Plex$' -Paths @("$env:ProgramFiles\Plex\Plex\Plex.exe", "$env:LOCALAPPDATA\Programs\Plex\Plex.exe") -Appx '*Plex*' -WingetId $plexId) {
                Add-Same; P 100 "Already installed"; L SUCCESS "Plex already installed - skipped"; return
            }
            P 5 "Installing $plexId"
            Install-Winget $plexId 'winget' 10 98
            P 100 "Done"
            L SUCCESS "Plex installed ($plexId)"
        } catch { L ERROR "Plex failed: $($_.Exception.Message)" }
    } },

    # Google Chrome (official Google enterprise MSI)
    @{ Name = "Install Google Chrome"; Script = {
        param($tempDir)
        try {
            $exes = @("$env:ProgramFiles\Google\Chrome\Application\chrome.exe", "${env:ProgramFiles(x86)}\Google\Chrome\Application\chrome.exe")
            if (@($exes | Where-Object { Test-Path -LiteralPath $_ }).Count -gt 0) { P 100 "Already installed"; Add-Same; L SUCCESS "Chrome already installed - skipped"; return }
            $f = Join-Path $tempDir 'googlechromestandaloneenterprise64.msi'
            P 0 "Downloading"
            Get-FileAny @('https://dl.google.com/dl/chrome/install/googlechromestandaloneenterprise64.msi') $f 0 45
            Test-InstallerFile $f
            Invoke-Installer 'msiexec.exe' ('/i "{0}" /qn /norestart' -f $f) 45 98
            L SUCCESS "Google Chrome installed"
        } catch { L ERROR "Chrome failed: $($_.Exception.Message)" }
    } },

    # Discord (official installer, silent mode -s): CLEAN install (previous Discord removed first) + lightweight configuration for gaming
    @{ Name = "Install Discord + Gaming Optimization"; Timeout = 600; Script = {
        param($tempDir)
        try {
            $tn = 'CleanWindows-DiscordAsUser'
            # Result flags. Do not "return $true" from these helpers: L and P write to the
            # job output, and a captured return value would swallow those lines (or look true
            # just because a log line was emitted).
            $asUser = @{ Ok = $false }
            $install = @{ Done = $false }
            # The signed-in user: if UAC was confirmed with ANOTHER administrator account, the elevated script
            # runs in that account's profile. Discord must be installed for the user sitting at the PC.
            # Match on SID: Win32_ComputerSystem.UserName and the elevated token often spell the same account differently.
            $me = [Security.Principal.WindowsIdentity]::GetCurrent().Name
            $mySid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
            $user = $me
            $prof = $env:USERPROFILE
            $sid = $null
            $elevated = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]"Administrator")
            if ($elevated) {
                $console = $null
                try { $console = [string](Get-CimInstance Win32_ComputerSystem -ErrorAction Stop).UserName } catch { }
                if ($console) {
                    $consoleSid = $null
                    try { $consoleSid = (New-Object Security.Principal.NTAccount($console)).Translate([Security.Principal.SecurityIdentifier]).Value } catch { }
                    if ($consoleSid -and ($consoleSid -ne $mySid)) {
                        $resolved = $false
                        try {
                            $pp = [Environment]::ExpandEnvironmentVariables([string](Get-ItemProperty -LiteralPath "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList\$consoleSid" -ErrorAction Stop).ProfileImagePath)
                            if ($pp -and (Test-Path -LiteralPath $pp -ErrorAction SilentlyContinue)) {
                                $user = $console
                                $prof = $pp
                                $sid = $consoleSid
                                $resolved = $true
                                L WARNING "Script runs as $me but the signed-in user is $user : Discord is installed for $user ($prof)"
                            }
                        } catch { }
                        if (-not $resolved) { L WARNING "Signed-in user is $console but their profile could not be resolved; Discord is installed for $me" }
                    }
                }
            }
            if ($prof -eq $env:USERPROFILE) { $dLocal = $env:LOCALAPPDATA; $dData = Join-Path $env:APPDATA 'discord' }
            else { $dLocal = Join-Path $prof 'AppData\Local'; $dData = Join-Path $prof 'AppData\Roaming\discord' }
            $dRoot    = Join-Path $dLocal 'Discord'
            $dUpdate  = Join-Path $dRoot 'Update.exe'
            $dSetFile = Join-Path $dData 'settings.json'
            $sq       = Join-Path $dLocal 'SquirrelTemp'
            # HKCU of the account Discord is installed for. An elevated admin's HKCU is a different hive.
            $regRoot  = if ($sid) { "Registry::HKEY_USERS\$sid" } else { 'HKCU:' }
            # The installer must be in a folder the target user can execute. Another admin's %TEMP% is not.
            $stage = $tempDir
            if ($sid) {
                $stage = Join-Path $dLocal 'Temp\CleanWindows'
                if (-not (Test-Path -LiteralPath $stage -ErrorAction SilentlyContinue)) { New-Item -ItemType Directory -Path $stage -Force | Out-Null }
                & icacls.exe $stage /grant "${user}:(OI)(CI)RX" /Q *> $null
            }

            function Test-UnderPath([string]$File, [string]$Root) {
                if (-not $File -or -not $Root) { return $false }
                $f = $File.TrimEnd('\')
                $r = $Root.TrimEnd('\')
                return $f.Equals($r, [StringComparison]::OrdinalIgnoreCase) -or $f.StartsWith($r + '\', [StringComparison]::OrdinalIgnoreCase)
            }
            function Test-ProcFile([string]$Name, [string]$FullPath) {
                if (-not $Name -or -not $FullPath) { return $false }
                foreach ($p in @(Get-Process -Name $Name -ErrorAction SilentlyContinue)) {
                    try {
                        if ($p.Path -and [string]::Equals([string]$p.Path, $FullPath, [StringComparison]::OrdinalIgnoreCase)) { return $true }
                    } catch { }
                }
                return $false
            }
            # Stops Discord and its updater. SquirrelTemp is shared by every Squirrel app, so it is
            # included only for the explicit cleanup / abort (-SweepTemp), and only this user's folder.
            function Stop-Discord([switch]$SweepTemp) {
                Get-Process -Name 'Discord','DiscordSetup' -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
                Get-Process -Name 'Update' -ErrorAction SilentlyContinue | Where-Object {
                    $kill = $false
                    try {
                        if ($_.Path) {
                            $p = [string]$_.Path
                            if (Test-UnderPath $p $dRoot) { $kill = $true }
                            elseif ($SweepTemp -and (Test-UnderPath $p $sq)) { $kill = $true }
                        }
                    } catch { $kill = $false }
                    $kill
                } | Stop-Process -Force -ErrorAction SilentlyContinue
                Start-Sleep -Seconds 2
            }
            # Deletes a folder / file, with retries (files can stay locked a few seconds after the process is killed)
            function Remove-DiscordPath([string]$Path) {
                for ($r = 0; $r -lt 5 -and (Test-Path -LiteralPath $Path -ErrorAction SilentlyContinue); $r++) {
                    Remove-Item -LiteralPath $Path -Recurse -Force -ErrorAction SilentlyContinue
                    if (Test-Path -LiteralPath $Path -ErrorAction SilentlyContinue) { Start-Sleep -Seconds 2 }
                }
                return -not (Test-Path -LiteralPath $Path -ErrorAction SilentlyContinue)
            }
            # Reads / writes Discord's settings.json (UTF-8 WITHOUT BOM, otherwise Discord cannot read it)
            function Get-DiscordSettings {
                $o = $null
                if (Test-Path -LiteralPath $dSetFile) { try { $o = Get-Content -LiteralPath $dSetFile -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop } catch { $o = $null } }
                if (-not $o) { $o = New-Object psobject }
                return $o
            }
            function Save-DiscordSettings($o) {
                if (-not (Test-Path -LiteralPath $dData)) { New-Item -ItemType Directory -Path $dData -Force | Out-Null }
                [IO.File]::WriteAllText($dSetFile, ($o | ConvertTo-Json -Depth 10), (New-Object System.Text.UTF8Encoding($false)))
            }
            # True while DiscordSetup or Discord's own Update.exe is still running.
            # A silent install does not leave Discord.exe open, so that process is not the signal.
            function Test-DiscordInstallerRunning {
                if (@(Get-Process -Name 'DiscordSetup' -ErrorAction SilentlyContinue).Count -gt 0) { return $true }
                foreach ($p in @(Get-Process -Name 'Update' -ErrorAction SilentlyContinue)) {
                    try { if ($p.Path -and (Test-UnderPath ([string]$p.Path) $dRoot)) { return $true } } catch { }
                }
                return $false
            }

            # Runs a program as the signed-in user WITHOUT elevation (one-shot scheduled task, RunLevel Limited).
            # Discord is a per-user app: started as administrator, its updater gets confused.
            # Fallback if the scheduled task cannot be used: a shortcut opened by Explorer, which also runs non-elevated.
            # Sets $asUser.Ok when the program was started.
            function Start-AsUser([string]$Exe, [string]$Arguments) {
                $asUser.Ok = $false
                $leaf = Split-Path $Exe -Leaf
                $procName = [IO.Path]::GetFileNameWithoutExtension($Exe)
                if ($elevated) {
                    $res = $null
                    try {
                        Unregister-ScheduledTask -TaskName $tn -Confirm:$false -ErrorAction SilentlyContinue
                        $wd = Split-Path $Exe -Parent
                        $act = if ($Arguments) { New-ScheduledTaskAction -Execute $Exe -Argument $Arguments -WorkingDirectory $wd } else { New-ScheduledTaskAction -Execute $Exe -WorkingDirectory $wd }
                        $prn = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Limited
                        # 15 minutes: the previous 10 minute task limit can stop Setup.exe while this script is still waiting.
                        $set = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Minutes 15)
                        Register-ScheduledTask -TaskName $tn -Action $act -Principal $prn -Settings $set -Force -ErrorAction Stop | Out-Null
                        Start-ScheduledTask -TaskName $tn -ErrorAction Stop
                        # LastTaskResult often stays 0x41303 (267011, "has not run") until the task exits, and a stale
                        # 0 from an older run must not count. A second launch while the first is running breaks Setup.
                        for ($w = 0; $w -lt 15; $w++) {
                            Start-Sleep -Seconds 1
                            $state = ''
                            $res = $null
                            $recent = $false
                            try { $state = [string](Get-ScheduledTask -TaskName $tn -ErrorAction SilentlyContinue).State } catch { }
                            try {
                                $info = Get-ScheduledTaskInfo -TaskName $tn -ErrorAction SilentlyContinue
                                if ($info) {
                                    $res = $info.LastTaskResult
                                    $lrt = [datetime]$info.LastRunTime
                                    if ($lrt.Year -gt 2000) { $recent = (([datetime]::Now) - $lrt).TotalSeconds -lt 30 }
                                }
                            } catch { }
                            if ($state -in 'Running', 'Queued') { $asUser.Ok = $true; return }
                            if ($res -eq 267009) { $asUser.Ok = $true; return }   # 0x41301 = still running
                            if ($res -eq 0 -and $recent) { $asUser.Ok = $true; return }
                            if (Test-ProcFile $procName $Exe) { $asUser.Ok = $true; return }
                            if ($procName -eq 'DiscordSetup' -and @(Get-Process -Name 'DiscordSetup' -ErrorAction SilentlyContinue).Count -gt 0) { $asUser.Ok = $true; return }
                            # A real exit code (not "has not run", not a stale 0) means this start failed.
                            if ($state -eq 'Ready' -and $null -ne $res -and $res -ne 267011 -and -not ($res -eq 0 -and -not $recent)) { break }
                        }
                        $hex = if ($null -eq $res) { 'n/a' } else { '0x{0:X8}' -f ($res -band 0xFFFFFFFFL) }
                        L WARNING "Scheduled task could not start ${leaf} (result $hex)"
                    } catch { L WARNING "Scheduled task could not start ${leaf}: $($_.Exception.Message.Split("`n")[0])" }
                    # Drop the task before the fallback so a late start cannot run a second copy.
                    Unregister-ScheduledTask -TaskName $tn -Confirm:$false -ErrorAction SilentlyContinue
                    if (Test-ProcFile $procName $Exe) { $asUser.Ok = $true; return }
                    try {
                        $lnk = Join-Path (Split-Path $Exe -Parent) 'CleanWindows-DiscordRun.lnk'
                        $ws = New-Object -ComObject WScript.Shell
                        $sc = $ws.CreateShortcut($lnk)
                        $sc.TargetPath = $Exe
                        if ($Arguments) { $sc.Arguments = $Arguments }
                        $sc.WorkingDirectory = Split-Path $Exe -Parent
                        $sc.Save()
                        if ($sid) { & icacls.exe $lnk /grant "${user}:RX" /Q *> $null }
                        Start-Process -FilePath "$env:WINDIR\explorer.exe" -ArgumentList "`"$lnk`"" -ErrorAction Stop
                        L INFO "Started through Explorer (non-elevated): $leaf $Arguments"
                        $asUser.Ok = $true
                        return
                    } catch { L WARNING "Explorer launch failed: $($_.Exception.Message.Split("`n")[0])" }
                }
                # Last resort: start it directly (the script is not elevated, or both methods above failed)
                try {
                    if ($Arguments) { Start-Process -FilePath $Exe -ArgumentList $Arguments -WindowStyle Hidden -ErrorAction Stop }
                    else { Start-Process -FilePath $Exe -WindowStyle Hidden -ErrorAction Stop }
                    if ($elevated) { L WARNING "$leaf started directly from the elevated script" }
                    $asUser.Ok = $true
                    return
                }
                catch { L ERROR "Cannot start ${leaf}: $($_.Exception.Message.Split("`n")[0])"; return }
            }
            # Silent install (-s) never launches Discord and skips --squirrel-firstrun (Squirrel returns
            # before that step). Wait until Setup.exe / Discord's Update.exe have been quiet and Update.exe
            # is on disk. Do not kill the installer here: that left a half-written install.
            # Sets $install.Done. $ExistedBefore: a leftover Update.exe is not success unless this run's installer was seen.
            function Wait-DiscordInstall([int]$From, [string]$Label, [int]$Max, [bool]$ExistedBefore) {
                $install.Done = $false
                $quiet = 0
                $seen = $false
                for ($k = 0; $k -lt $Max; $k++) {
                    $busy = Test-DiscordInstallerRunning
                    if ($busy) { $seen = $true }
                    $ready = Test-Path -LiteralPath $dUpdate -ErrorAction SilentlyContinue
                    $fresh = $ready -and ((-not $ExistedBefore) -or $seen)
                    if ($fresh -and -not $busy) {
                        $quiet++
                        if ($quiet -ge 8) { $install.Done = $true; return }
                    } else { $quiet = 0 }
                    $pct = $From + [int](35.0 * ($k + 1) / $Max)
                    if ($pct -gt 69) { $pct = 69 }
                    P $pct ("{0}... {1}s" -f $Label, $k)
                    Start-Sleep -Seconds 1
                }
            }
            # Known bug of Discord's SILENT installer (-s): the first normal launch fails with
            # "InconsistentInstallerState - Attempt to install host that is currently running".
            # "--squirrel-firstrun" only moves app-x.x.x\installer.db to %LOCALAPPDATA%\Discord\installer.db:
            # the same move is done here directly (no Discord launch, no race with the updater).
            function Complete-DiscordFirstRun {
                $app = Get-ChildItem -LiteralPath $dRoot -Directory -Filter 'app-*' -ErrorAction SilentlyContinue |
                       Sort-Object { try { [version]($_.Name -replace '^app-', '') } catch { [version]'0.0' } } -Descending | Select-Object -First 1
                if (-not $app) { return }
                $src = Join-Path $app.FullName 'installer.db'
                $dst = Join-Path $dRoot 'installer.db'
                if (Test-Path -LiteralPath $src -ErrorAction SilentlyContinue) {
                    # Windows PowerShell 5.1 Move-Item -Force does not overwrite an existing file.
                    $moved = $false
                    $moveErr = $null
                    for ($r = 0; $r -lt 5 -and -not $moved; $r++) {
                        try {
                            if (Test-Path -LiteralPath $dst -ErrorAction SilentlyContinue) { Remove-Item -LiteralPath $dst -Force -ErrorAction Stop }
                            Move-Item -LiteralPath $src -Destination $dst -Force -ErrorAction Stop
                            $moved = $true
                        } catch {
                            $moveErr = $_.Exception.Message.Split("`n")[0]
                            Start-Sleep -Seconds 2
                        }
                    }
                    if ($moved) { Add-Changed; L INFO "Discord first-run step done ($($app.Name)\installer.db moved to $dst): prevents the 'InconsistentInstallerState' error" }
                    else { L WARNING "Could not move installer.db: $moveErr" }
                } elseif (Test-Path -LiteralPath $dst -ErrorAction SilentlyContinue) { Add-Same }
                else { L WARNING "installer.db not found in $($app.Name): Discord may show 'InconsistentInstallerState' on first launch" }
            }

            # === 1) Download the latest installer FIRST (nothing is removed if the download fails) ===
            $f = Join-Path $stage 'DiscordSetup.exe'
            P 0 "Downloading"
            Get-FileAny @('https://discord.com/api/downloads/distributions/app/installers/latest?channel=stable&platform=win&arch=x64') $f 0 25
            Test-InstallerFile $f
            if ($sid) { & icacls.exe $f /grant "${user}:RX" /Q *> $null }

            # === 2) Clean removal of any existing Discord ===
            P 26 "Closing Discord / updater"
            Stop-Discord -SweepTemp
            if (Test-Path -LiteralPath $dUpdate -ErrorAction SilentlyContinue) {
                P 28 "Uninstalling previous Discord"
                Start-AsUser $dUpdate '--uninstall -s'
                if ($asUser.Ok) {
                    for ($k = 0; $k -lt 60 -and (Test-Path -LiteralPath $dUpdate -ErrorAction SilentlyContinue); $k++) { Start-Sleep -Seconds 1 }
                }
                Unregister-ScheduledTask -TaskName $tn -Confirm:$false -ErrorAction SilentlyContinue
                Stop-Discord -SweepTemp
                L INFO "Previous Discord uninstalled"
            }
            # Leftovers: program folder, user data (settings, login, caches), Squirrel temp, shortcuts, uninstall entry
            $left = @($dRoot, $dData, $sq,
                      (Join-Path $prof 'Desktop\Discord.lnk'),
                      (Join-Path ([Environment]::GetFolderPath('CommonDesktopDirectory')) 'Discord.lnk'),
                      (Join-Path $prof 'AppData\Roaming\Microsoft\Windows\Start Menu\Programs\Discord Inc'),
                      (Join-Path $prof 'AppData\Roaming\Microsoft\Windows\Start Menu\Programs\Discord.lnk'))
            if (-not $sid) {
                try {
                    $knownDesk = [Environment]::GetFolderPath('Desktop')
                    if ($knownDesk) { $left += (Join-Path $knownDesk 'Discord.lnk') }
                } catch { }
            }
            $removed = 0
            foreach ($lp in $left) {
                if ($lp -and (Test-Path -LiteralPath $lp -ErrorAction SilentlyContinue)) {
                    if (Remove-DiscordPath $lp) { $removed++ } else { L WARNING "Could not remove leftover: $lp" }
                }
            }
            Remove-Item -LiteralPath "$regRoot\Software\Microsoft\Windows\CurrentVersion\Uninstall\Discord" -Recurse -Force -ErrorAction SilentlyContinue
            Remove-ItemProperty -LiteralPath "$regRoot\Software\Microsoft\Windows\CurrentVersion\Run" -Name 'Discord' -ErrorAction SilentlyContinue
            if ($removed -gt 0) { L INFO "Discord leftovers removed ($removed item(s)): clean install" }

            # === 3) Fresh install of the latest version, as the signed-in user (not as admin) ===
            P 32 "Installing (as the signed-in user, not as admin)"
            $existedBefore = [bool](Test-Path -LiteralPath $dUpdate -ErrorAction SilentlyContinue)
            Start-AsUser $f '-s'
            if (-not $asUser.Ok) { L ERROR "Discord installer could not be started"; return }
            Wait-DiscordInstall 32 'Silent install' 230 $existedBefore
            if (-not $install.Done) {
                Stop-Discord -SweepTemp
                Unregister-ScheduledTask -TaskName $tn -Confirm:$false -ErrorAction SilentlyContinue
                $slog = Join-Path $sq 'SquirrelSetup.log'
                $detail = ''
                if (Test-Path -LiteralPath $slog -ErrorAction SilentlyContinue) {
                    try {
                        $tail = @(Get-Content -LiteralPath $slog -Tail 4 -ErrorAction Stop | ForEach-Object { ($_ -replace '\s+', ' ').Trim() } | Where-Object { $_ })
                        if ($tail.Count -gt 0) { $detail = ' / ' + ($tail -join ' / ') }
                        if ($detail.Length -gt 360) { $detail = $detail.Substring(0, 360) }
                    } catch { }
                }
                L ERROR "Discord was not installed: $dUpdate not found or the installer was still running (setup log: $slog)$detail"
                return
            }
            Unregister-ScheduledTask -TaskName $tn -Confirm:$false -ErrorAction SilentlyContinue
            Add-Changed
            L SUCCESS "Discord installed (latest version, clean install, as $user)"

            # === 4) First-run step (installer.db) ===
            P 70 "Finishing Discord setup (first run)"
            Stop-Discord
            Complete-DiscordFirstRun

            # === Gaming optimization (applied every run, only what differs) ===
            P 92 "Optimizing Discord"
            if (Get-Process -Name 'Discord' -ErrorAction SilentlyContinue) {
                # Discord rewrites settings.json when it closes: it must be closed to apply the settings
                L INFO "Discord was running: closed to apply its settings (start it again when needed)"
                Stop-Discord
            }
            $o = Get-DiscordSettings
            $want = [ordered]@{
                OPEN_ON_STARTUP  = $false   # no auto-start with Windows (start it when you play)
                MINIMIZE_TO_TRAY = $false   # closing the window really quits Discord (no hidden background process)
                START_MINIMIZED  = $false
            }
            $dirty = $false
            foreach ($k in $want.Keys) {
                $cur = $o.PSObject.Properties[$k]
                if ($cur -and $cur.Value -eq $want[$k]) { Add-Same }
                else { $o | Add-Member -NotePropertyName $k -NotePropertyValue $want[$k] -Force; Add-Changed; $dirty = $true }
            }
            if ($o.PSObject.Properties['SKIP_HOST_UPDATE']) { $o.PSObject.Properties.Remove('SKIP_HOST_UPDATE'); $dirty = $true }   # normal updates again
            if ($dirty) { Save-DiscordSettings $o; L INFO "Discord settings: no auto-start, no tray (closing = quit)" }

            # Startup entry (Windows Run key + Task Manager > Startup)
            $run = "$regRoot\Software\Microsoft\Windows\CurrentVersion\Run"
            if ((Get-ItemProperty -LiteralPath $run -ErrorAction SilentlyContinue).Discord) {
                Remove-ItemProperty -LiteralPath $run -Name 'Discord' -ErrorAction SilentlyContinue; Add-Changed; L INFO "Discord removed from Windows startup"
            } else { Add-Same }

            # Caches (rebuilt by Discord on demand): frees space and avoids a slow, bloated cache
            P 96 "Clearing Discord caches"
            $freed = 0
            foreach ($cd in 'Cache', 'Code Cache', 'GPUCache', 'DawnCache', 'DawnGraphiteCache', 'DawnWebGPUCache') {
                $cp = Join-Path $dData $cd
                if (Test-Path -LiteralPath $cp) {
                    try { $freed += (Get-ChildItem -LiteralPath $cp -Recurse -File -Force -ErrorAction SilentlyContinue | Measure-Object Length -Sum).Sum } catch { }
                    Remove-Item -LiteralPath $cp -Recurse -Force -ErrorAction SilentlyContinue
                }
            }
            if ($freed -gt 1MB) { L INFO ("Discord caches cleared: {0:N0} MB" -f ($freed / 1MB)) }
            # Discord's "Reduced motion" follows Windows ("Sync with computer", on by default): the
            # "Windows Performance" task turns Windows animations off, so Discord animations follow.
            L INFO "In Discord (account settings, not stored on the PC): Accessibility > Reduced motion, Autoplay GIFs off, Animated emoji off; Game Overlay off; Advanced > Hardware acceleration ON"
            P 100 "Done"
            L SUCCESS "Discord optimized for gaming"
        } catch { L ERROR "Discord failed: $($_.Exception.Message)" }
        finally { try { if ($tn) { Unregister-ScheduledTask -TaskName $tn -Confirm:$false -ErrorAction SilentlyContinue } } catch { } }
    } },

    # NanaZip (modern archiver, 7-Zip fork): winget (Microsoft Store / MSIX)
    @{ Name = "Install NanaZip"; Script = {
        param($tempDir)
        try {
            if (Get-AppxPackage -Name '*NanaZip*' -ErrorAction SilentlyContinue) { P 100 "Already installed"; Add-Same; L SUCCESS "NanaZip already installed - skipped"; return }
            P 5 "Installing NanaZip"
            Install-Winget 'M2Team.NanaZip' 'winget' 8 98
            P 100 "Done"
            if (Get-AppxPackage -Name '*NanaZip*' -ErrorAction SilentlyContinue) { L SUCCESS "NanaZip installed" }
            else { L WARNING "winget finished but the NanaZip package was not found" }
        } catch { L ERROR "NanaZip failed: $($_.Exception.Message)" }
    } },

    # Notepad++ (official installer via winget, silent mode)
    @{ Name = "Install Notepad++"; Script = {
        param($tempDir)
        try {
            $exes = @("$env:ProgramFiles\Notepad++\notepad++.exe", "${env:ProgramFiles(x86)}\Notepad++\notepad++.exe")
            if (@($exes | Where-Object { Test-Path -LiteralPath $_ }).Count -gt 0) { P 100 "Already installed"; Add-Same; L SUCCESS "Notepad++ already installed - skipped"; return }
            P 5 "Installing Notepad++"
            Install-Winget 'Notepad++.Notepad++' 'winget' 8 98
            P 100 "Done"
            if (@($exes | Where-Object { Test-Path -LiteralPath $_ }).Count -gt 0) { L SUCCESS "Notepad++ installed" }
            else { L WARNING "winget finished but notepad++.exe was not found at the default path" }
        } catch { L ERROR "Notepad++ failed: $($_.Exception.Message)" }
    } },

    # Runtimes useful for games (legacy VC++ + .NET): avoids "missing DLL" errors when launching old games
    @{ Name = "Gaming Runtimes (legacy VC++ + .NET)"; Timeout = 600; Script = {
        param($tempDir)
        try {
            if (-not (Get-WingetPath)) { P 100 "No winget"; L SKIP "winget not available - runtimes skipped"; return }
            $pkgs = @(
                'Microsoft.VCRedist.2005.x86', 'Microsoft.VCRedist.2005.x64',
                'Microsoft.VCRedist.2008.x86', 'Microsoft.VCRedist.2008.x64',
                'Microsoft.VCRedist.2010.x86', 'Microsoft.VCRedist.2010.x64',
                'Microsoft.VCRedist.2012.x86', 'Microsoft.VCRedist.2012.x64',
                'Microsoft.VCRedist.2013.x86', 'Microsoft.VCRedist.2013.x64',
                'Microsoft.DotNet.DesktopRuntime.8'
            )
            # Detection (uninstall registry display names): skip what is already installed
            $detect = @{
                'Microsoft.VCRedist.2005.x86' = 'Microsoft Visual C\+\+ 2005 Redistributable$'
                'Microsoft.VCRedist.2005.x64' = 'Microsoft Visual C\+\+ 2005 Redistributable \(x64\)'
                'Microsoft.VCRedist.2008.x86' = 'Microsoft Visual C\+\+ 2008 Redistributable - x86'
                'Microsoft.VCRedist.2008.x64' = 'Microsoft Visual C\+\+ 2008 Redistributable - x64'
                'Microsoft.VCRedist.2010.x86' = 'Microsoft Visual C\+\+ 2010\s+x86 Redistributable'
                'Microsoft.VCRedist.2010.x64' = 'Microsoft Visual C\+\+ 2010\s+x64 Redistributable'
                'Microsoft.VCRedist.2012.x86' = 'Microsoft Visual C\+\+ 2012 Redistributable \(x86\)'
                'Microsoft.VCRedist.2012.x64' = 'Microsoft Visual C\+\+ 2012 Redistributable \(x64\)'
                'Microsoft.VCRedist.2013.x86' = 'Microsoft Visual C\+\+ 2013 Redistributable \(x86\)'
                'Microsoft.VCRedist.2013.x64' = 'Microsoft Visual C\+\+ 2013 Redistributable \(x64\)'
                'Microsoft.DotNet.DesktopRuntime.8' = 'Microsoft Windows Desktop Runtime - 8\.'
            }
            $ok = 0; $ko = 0; $i = 0; $present = 0
            foreach ($pkg in $pkgs) {
                $i++
                $from = [int](100 * ($i - 1) / $pkgs.Count); $to = [Math]::Max($from + 1, [int](100 * $i / $pkgs.Count) - 1)
                if (Test-AppInstalled -NameRx $detect[$pkg]) { $present++; $ok++; Add-Same; L INFO "Already installed: $pkg"; P $to "Already installed: $pkg"; continue }
                try { Install-Winget $pkg 'winget' $from $to; $ok++ }
                catch { $ko++; L INFO "Runtime not installed: $pkg ($($_.Exception.Message))" }
            }
            P 100 "Done"
            if ($ok -gt 0) { L SUCCESS "Gaming runtimes: $ok installed / up to date ($present already present, skipped), $ko unavailable" }
            else { L WARNING "No gaming runtime could be installed (winget unavailable or offline)" }
        } catch { L ERROR "Gaming runtimes failed: $($_.Exception.Message)" }
    } },

    # ================= NVIDIA =================
    # NVCleanstall (TechPowerUp): installed, but it has NO command line to install a driver without its UI.
    # So the script reproduces its result ("debloated" driver) with the NVIDIA installer and component selection.
    @{ Name = "NVIDIA - Install NVCleanstall (TechPowerUp)"; Script = {
        param($tempDir)
        try {
            if (@(Get-NvidiaGpu).Count -eq 0) { P 100 "No NVIDIA GPU"; L SKIP "No NVIDIA GPU detected - NVIDIA tasks skipped"; return }
            if (Test-AppInstalled -NameRx 'NVCleanstall' -Paths @("$env:ProgramFiles\NVCleanstall\NVCleanstall.exe", "${env:ProgramFiles(x86)}\NVCleanstall\NVCleanstall.exe") -WingetId 'TechPowerUp.NVCleanstall') {
                Add-Same; P 100 "Already installed"; L SUCCESS "NVCleanstall already installed - skipped"; return
            }
            P 5 "Installing NVCleanstall"
            Install-Winget 'TechPowerUp.NVCleanstall' 'winget' 10 98
            P 100 "Done"
            L SUCCESS "NVCleanstall installed (manual use only - no unattended mode exists)"
        } catch { L ERROR "NVCleanstall install failed: $($_.Exception.Message)" }
    } },

    @{ Name = "NVIDIA - Download latest Game Ready driver"; Timeout = 900; Script = {
        param($tempDir)
        try {
            # Drop a leftover state file first, so a failed lookup cannot leave the previous run's driver for the install task.
            $stateFile = Join-Path $tempDir 'nvidia_state.json'
            if (Test-Path -LiteralPath $stateFile) { Remove-Item -LiteralPath $stateFile -Force -ErrorAction SilentlyContinue }

            $gpu = @(Get-NvidiaGpu)
            if ($gpu.Count -eq 0) { P 100 "No NVIDIA GPU"; L SKIP "No NVIDIA GPU detected - skipped"; return }
            $named = @($gpu | Where-Object { $_.Name -match 'GeForce|Quadro|RTX|GTX' })
            $pick = if ($named.Count -gt 0) { $named[0] } else { $gpu[0] }
            $gpuName = [string]$pick.Name
            L INFO "NVIDIA GPU: $gpuName - installed driver $($pick.DriverVersion)"

            # Desktop RTX 4080 fallback, from lookupValueSearch.aspx (GeForce / RTX 40 Series / NVIDIA GeForce RTX 4080).
            # psid 127 = "GeForce RTX 40 Series"; pfid 999 = "NVIDIA GeForce RTX 4080" (SUPER is 1041; Laptop is series 129 / pfid 1005).
            $psid = 127
            $pfid = 999
            $resolved = $false
            $notebook = $gpuName -match 'Laptop|Notebook|Max-Q'
            $kind = 'desktop'

            P 2 "Resolving the NVIDIA product id"
            try {
                [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
                $types = @((Invoke-RestMethod -Uri 'https://www.nvidia.com/Download/API/lookupValueSearch.aspx?TypeID=1' -UseBasicParsing -ErrorAction Stop).LookupValueSearch.LookupValues.LookupValue)
                $gf = @($types | Where-Object { [string]$_.Name -eq 'GeForce' } | Select-Object -First 1)
                $parent = if ($gf.Count -gt 0 -and $gf[0].Value) { [string]$gf[0].Value } else { '1' }
                $series = @((Invoke-RestMethod -Uri "https://www.nvidia.com/Download/API/lookupValueSearch.aspx?TypeID=2&ParentID=$parent" -UseBasicParsing -ErrorAction Stop).LookupValueSearch.LookupValues.LookupValue)

                $hint = $null
                if ($gpuName -match 'RTX\s+(\d)\d{3}') { $hint = "GeForce RTX $($Matches[1])0 Series" }
                elseif ($gpuName -match 'GTX\s+16\d{2}') {
                    if ($notebook) { $hint = 'GeForce GTX 16 Series' } else { $hint = 'GeForce 16 Series' }
                }
                elseif ($gpuName -match 'GTX\s+10\d{2}|GT\s+10\d{2}') { $hint = 'GeForce 10 Series' }
                elseif ($gpuName -match 'MX\s*(\d+)') {
                    $band = [int]([Math]::Floor([int]$Matches[1] / 100) * 100)
                    if ($band -lt 100) { $band = 100 }
                    $hint = "GeForce MX$band Series"
                }
                elseif ($gpuName -match 'GTX\s+(\d)\d{2}') { $hint = "GeForce $($Matches[1])00 Series" }

                $psidPick = $null
                if ($hint) {
                    $cands = @($series | Where-Object {
                        $sn = [string]$_.Name
                        $isNb = $sn -match 'Notebook'
                        ($sn -like "$hint*") -and (($notebook -and $isNb) -or ((-not $notebook) -and (-not $isNb)))
                    })
                    $exactName = if ($notebook) { "$hint (Notebooks)" } else { $hint }
                    $exact = @($cands | Where-Object { [string]$_.Name -eq $exactName -or [string]$_.Name -eq "$hint (Notebook)" })
                    if ($exact.Count -gt 0) { $psidPick = $exact[0] }
                    elseif ($cands.Count -ge 1) { $psidPick = $cands[0]; L INFO "NVIDIA series match for '$hint': $($cands[0].Name)" }
                }
                if ($psidPick) {
                    $psidTry = [int]$psidPick.Value
                    L INFO "NVIDIA product series: $($psidPick.Name) (psid=$psidTry)"
                    $prods = @((Invoke-RestMethod -Uri "https://www.nvidia.com/Download/API/lookupValueSearch.aspx?TypeID=3&ParentID=$psidTry" -UseBasicParsing -ErrorAction Stop).LookupValueSearch.LookupValues.LookupValue)
                    $norm = {
                        param($n)
                        $s = ([string]$n).Trim() -replace '^NVIDIA\s+', ''
                        $s = $s -replace '\s+', ' '
                        return $s.ToLowerInvariant()
                    }
                    $want = & $norm $gpuName
                    $match = @($prods | Where-Object { (& $norm $_.Name) -eq $want })
                    if ($match.Count -gt 0) {
                        $psid = $psidTry
                        $pfid = [int]$match[0].Value
                        $resolved = $true
                        if ($notebook) { $kind = 'notebook' }
                        L INFO "NVIDIA product: $($match[0].Name) (pfid=$pfid)"
                    } else {
                        L INFO "No NVIDIA product named '$gpuName' under series $($psidPick.Name)"
                    }
                } else {
                    L INFO "No NVIDIA product series matched '$gpuName'"
                }
            } catch {
                L INFO "NVIDIA product lookup failed: $($_.Exception.Message)"
            }

            if (-not $resolved) {
                $psid = 127
                $pfid = 999
                $kind = 'desktop'
                L INFO "Could not resolve psid/pfid for '$gpuName' - using desktop GeForce RTX 4080 fallback (psid=127, pfid=999)"
            }

            P 4 "Querying NVIDIA for the latest driver"
            $uri = "https://gfwsl.geforce.com/services_toolkit/services/com/nvidia/services/AjaxDriverService.php?func=DriverManualLookup&psid=$psid&pfid=$pfid&osID=135&languageCode=1033&beta=0&isWHQL=1&dltype=-1&dch=1&upCRD=0&qnf=0&sort1=0&numberOfResults=1"
            $resp = $null
            try { $resp = Invoke-RestMethod -Uri $uri -UseBasicParsing -ErrorAction Stop }
            catch {
                L WARNING "NVIDIA driver lookup failed (psid=$psid pfid=$pfid): $($_.Exception.Message) - driver install skipped"
                P 100 "Lookup failed"
                return
            }
            $info = @($resp.IDS.downloadInfo)[0]
            if (-not $info -or -not $info.DownloadURL) {
                L SKIP "No Game Ready driver for this GPU (psid=$psid pfid=$pfid, '$gpuName') - driver install skipped"
                P 100 "Not supported"
                return
            }
            $url = [string]$info.DownloadURL
            $ver = [string]$info.Version
            L INFO "Latest Game Ready driver: $ver (psid=$psid pfid=$pfid, $kind)"

            # Version already installed? ("32.0.15.7680" -> "576.80")
            $digits = ($pick.DriverVersion -replace '\.', '')
            $cur = if ($digits.Length -ge 5) { $digits.Substring($digits.Length - 5).Insert(3, '.') } else { '' }
            $out = Join-Path $tempDir "nvidia_driver_$ver.exe"
            $skip = ($cur -eq $ver)
            if ($skip) { Add-Same; L INFO "Driver $ver is already installed - download and install skipped" ; P 100 "Already up to date" }
            else {
                $alt = "https://international.download.nvidia.com/Windows/$ver/$ver-$kind-win10-win11-64bit-international-dch-whql.exe"
                Get-FileAny @($url, $alt) $out 5 98
            }
            $runId = ''
            $runFile = Join-Path $tempDir 'cleanwindows_run.id'
            if (Test-Path -LiteralPath $runFile) { $runId = ([string](Get-Content -LiteralPath $runFile -Raw)).Trim() }
            @{ Url = $url; Version = $ver; File = $out; Skip = $skip; RunId = $runId; Timestamp = [DateTime]::UtcNow.ToString('o'); PsId = $psid; PfId = $pfid; Kind = $kind } | ConvertTo-Json | Set-Content -LiteralPath $stateFile -Encoding UTF8
            P 100 "Done"
            L SUCCESS "NVIDIA driver $ver ready"
        } catch { L ERROR "NVIDIA driver download failed: $($_.Exception.Message)" }
    } },

    @{ Name = "NVIDIA - Debloated driver install (NVCleanstall-style)"; Timeout = 900; Script = {
        param($tempDir)
        try {
            if (@(Get-NvidiaGpu).Count -eq 0) { P 100 "No NVIDIA GPU"; L SKIP "No NVIDIA GPU detected - skipped"; return }
            $stateFile = Join-Path $tempDir 'nvidia_state.json'
            $state = $null
            $stateOk = $false
            if (Test-Path -LiteralPath $stateFile) {
                try { $state = Get-Content -LiteralPath $stateFile -Raw -Encoding UTF8 | ConvertFrom-Json } catch { $state = $null }
            }
            if ($state) {
                $runId = ''
                $runFile = Join-Path $tempDir 'cleanwindows_run.id'
                if (Test-Path -LiteralPath $runFile) { $runId = ([string](Get-Content -LiteralPath $runFile -Raw)).Trim() }
                $tsOk = $false
                $ageMin = 9999
                if ($state.Timestamp) {
                    try {
                        $ts = [DateTime]::Parse([string]$state.Timestamp, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind)
                        $ageMin = ([DateTime]::UtcNow - $ts.ToUniversalTime()).TotalMinutes
                        $tsOk = $true
                    } catch { $tsOk = $false }
                }
                # Run id is minted at script start; timestamp must belong to this run (download writes it at the end).
                if ($runId -and [string]$state.RunId -eq $runId -and $tsOk -and $ageMin -ge -2 -and $ageMin -le 30) { $stateOk = $true }
            }
            if (-not $stateOk -and (Test-Path -LiteralPath $stateFile)) {
                Remove-Item -LiteralPath $stateFile -Force -ErrorAction SilentlyContinue
                L INFO "Ignoring nvidia_state.json (missing, stale, or from another run)"
            }

            $doInstall = $false
            if (-not $stateOk) {
                P 15 "No package"
                L INFO "NVIDIA driver install skipped (no valid driver package from this run)"
            } elseif ($state.Skip) {
                Add-Same
                P 15 "Up to date"
                L SUCCESS "NVIDIA driver $($state.Version) already up to date - install skipped"
            } else {
                $doInstall = $true
            }

            if ($doInstall) {
                try {
                    if (-not (Test-Path -LiteralPath $state.File)) { throw "Driver package not found: $($state.File)" }
                    Test-InstallerFile $state.File

                    # --- Extraction (7-Zip: the NVIDIA installer is a self-extracting 7z archive) ---
                    $seven = Join-Path $tempDir '7zr.exe'
                    if (-not (Test-Path -LiteralPath $seven)) { P 1 "Downloading 7-Zip (7zr)"; Get-FileAny @('https://www.7-zip.org/a/7zr.exe') $seven 1 5 }
                    $dir = Join-Path $tempDir 'nvidia_extracted'
                    if (Test-Path -LiteralPath $dir) { Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue }
                    Invoke-Proc $seven ('x "{0}" -o"{1}" -y' -f $state.File, $dir) $tempDir 6 30 'Extracting driver package' 30
                    if ($global:LastExitCode2 -ne 0 -or -not (Get-ChildItem -LiteralPath $dir -Filter 'setup.exe' -Recurse -ErrorAction SilentlyContinue)) {
                        L WARNING "7zr could not extract the package - trying full 7-Zip"
                        Install-Winget '7zip.7zip' 'winget' 6 15
                        $seven2 = "$env:ProgramFiles\7-Zip\7z.exe"
                        if (-not (Test-Path -LiteralPath $seven2)) { throw "No tool available to extract the NVIDIA package" }
                        Invoke-Proc $seven2 ('x "{0}" -o"{1}" -y' -f $state.File, $dir) $tempDir 15 30 'Extracting driver package' 30
                    }
                    $setup = (Get-ChildItem -LiteralPath $dir -Filter 'setup.exe' -Recurse -ErrorAction SilentlyContinue | Select-Object -First 1).FullName
                    if (-not $setup) { throw "setup.exe not found in the extracted NVIDIA package" }
                    $root = Split-Path $setup

                    # --- Components: display driver (+ HDMI/DP audio + PhysX if present). No GeForce Experience / NVIDIA App / telemetry ---
                    P 31 "Selecting components"
                    $names = @()
                    foreach ($f in (Get-ChildItem -LiteralPath $root -Recurse -Filter '*.nvi' -ErrorAction SilentlyContinue)) {
                        $txt = Get-Content -LiteralPath $f.FullName -Raw -ErrorAction SilentlyContinue
                        if ($txt -match '<nvi[^>]*\sname="([^"]+)"') { $names += $Matches[1] }
                    }
                    L INFO ("NVIDIA package components found: " + ($names -join ', '))
                    $comps = @('Display.Driver')
                    foreach ($n in $names) { if ($n -match '^(HDAudio|Display\.PhysX|PhysX)' -and $comps -notcontains $n) { $comps += $n } }
                    L INFO ("Installing components: " + ($comps -join ', '))

                    # --- Silent install (clean install) ---
                    $flags = '-s -noreboot -noeula -nofinish -clean'
                    $installedComps = @($comps)
                    Invoke-Proc $setup ($flags + ' ' + ($comps -join ' ')) $root 32 95 'Installing NVIDIA driver (screen may flicker)' 90
                    $code = $global:LastExitCode2
                    if ($code -notin 0, 1 -and $comps.Count -gt 1) {
                        L WARNING "Install with $($comps.Count) components failed (code $code) - retrying with Display.Driver only"
                        Invoke-Proc $setup ($flags + ' Display.Driver') $root 32 95 'Installing NVIDIA driver (display driver only)' 90
                        $code = $global:LastExitCode2
                        $installedComps = @('Display.Driver')
                    }
                    if ($code -notin 0, 1) { throw "NVIDIA setup failed (exit code $code)" }
                    if ($code -eq 1) { L INFO "NVIDIA driver installed - reboot required" }

                    Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
                    $hasAudio = @($installedComps | Where-Object { $_ -match 'HDAudio' }).Count -gt 0
                    $hasPhysX = @($installedComps | Where-Object { $_ -match 'PhysX' }).Count -gt 0
                    $parts = @('display driver')
                    if ($hasAudio) { $parts += 'HDMI/DP audio' }
                    if ($hasPhysX) { $parts += 'PhysX' }
                    $missing = @()
                    if (-not $hasAudio) { $missing += 'HDMI/DP audio was not installed' }
                    if (-not $hasPhysX) { $missing += 'PhysX was not installed' }
                    $detail = ($parts -join ' + ')
                    if ($missing.Count -gt 0) { $detail = $detail + '; ' + ($missing -join '; ') }
                    L SUCCESS "NVIDIA driver $($state.Version) installed ($detail; no GeForce Experience / NVIDIA App / telemetry)"
                } catch { L ERROR "NVIDIA driver install failed: $($_.Exception.Message)" }
            }

            # Telemetry cleanup runs even when the driver was already current (or the install was skipped).
            try {
                P 96 "Removing NVIDIA telemetry"
                foreach ($svc in 'NvTelemetryContainer') {
                    $k = "HKLM:\SYSTEM\CurrentControlSet\Services\$svc"
                    if (Test-Path -LiteralPath $k) { Stop-Service -Name $svc -Force -ErrorAction SilentlyContinue; try { Set-Reg $k 'Start' 4; L INFO "Service disabled: $svc" } catch { } }
                }
                Get-ScheduledTask -ErrorAction SilentlyContinue | Where-Object { $_.TaskName -match '^(NvTm|NvDriverUpdateCheck|NvProfileUpdater|NvNodeLauncher|NVIDIA GeForce Experience)' } | ForEach-Object {
                    try {
                        Unregister-ScheduledTask -TaskName $_.TaskName -TaskPath $_.TaskPath -Confirm:$false -ErrorAction Stop
                        L INFO "Scheduled task removed: $($_.TaskPath)$($_.TaskName)"
                    } catch { }
                }
                foreach ($rid in 'EnableRID44231', 'EnableRID64640', 'EnableRID66610') {
                    try { Set-Reg 'HKLM:\SOFTWARE\NVIDIA Corporation\Global\FTS' $rid 0 } catch { }
                }
                try { Set-Reg 'HKLM:\SOFTWARE\NVIDIA Corporation\NvControlPanel2\Client' 'OptInOrOutPreference' 0 } catch { }
            } catch { L WARNING "NVIDIA telemetry cleanup failed: $($_.Exception.Message)" }
            P 100 "Done"
        } catch { L ERROR "NVIDIA driver install failed: $($_.Exception.Message)" }
    } },

    @{ Name = "NVIDIA - Control Panel"; Script = {
        param($tempDir)
        try {
            if (@(Get-NvidiaGpu).Count -eq 0) { P 100 "No NVIDIA GPU"; L SKIP "No NVIDIA GPU detected - skipped"; return }
            if (Get-AppxPackage -AllUsers -Name 'NVIDIACorp.NVIDIAControlPanel' -ErrorAction SilentlyContinue) { P 100 "Already installed"; Add-Same; L SUCCESS "NVIDIA Control Panel already installed - skipped"; return }
            P 5 "Installing NVIDIA Control Panel (Microsoft Store)"
            Install-Winget '9NF8H0H7WMLT' 'msstore' 10 98
            P 100 "Done"
            if (Get-AppxPackage -AllUsers -Name 'NVIDIACorp.NVIDIAControlPanel' -ErrorAction SilentlyContinue) { L SUCCESS "NVIDIA Control Panel installed" }
            else { L WARNING "winget finished but the Control Panel is not listed yet - open the Microsoft Store and search 'NVIDIA Control Panel' if it is missing" }
        } catch { L ERROR "NVIDIA Control Panel failed: $($_.Exception.Message)" }
    } },

    # NVIDIA Profile Inspector (Orbmu2k, official GitHub releases): global "Base Profile" tweaks, merged (other settings kept)
    @{ Name = "NVIDIA - Profile Inspector Gaming Settings"; Timeout = 300; Script = {
        param($tempDir)
        try {
            if (@(Get-NvidiaGpu).Count -eq 0) { P 100 "No NVIDIA GPU"; L SKIP "No NVIDIA GPU detected - skipped"; return }
            # ReBAR in the profile does not replace the firmware switch. Report BAR1 when nvidia-smi can see it.
            L INFO "ReBAR also requires Above 4G Decoding and Re-Size BAR enabled in the BIOS (CSM off). The profile setting alone does not turn the BAR on."
            $smi = $null
            foreach ($c in @("$env:SystemRoot\System32\nvidia-smi.exe", "$env:ProgramFiles\NVIDIA Corporation\NVSMI\nvidia-smi.exe")) {
                if (Test-Path -LiteralPath $c) { $smi = $c; break }
            }
            if (-not $smi) { $cmd = Get-Command nvidia-smi.exe -ErrorAction SilentlyContinue; if ($cmd) { $smi = $cmd.Source } }
            $driverLoaded = $false
            if ($smi) {
                $q = Invoke-Native $smi @('--query-gpu=name', '--format=csv,noheader')
                if ($q.Code -eq 0 -and $q.Out.Trim()) { $driverLoaded = $true }
                try {
                    $m = Invoke-Native $smi @('-q', '-d', 'MEMORY')
                    $bm = [regex]::Match($m.Out, '(?s)BAR1 Memory Usage\s+Total\s*:\s*(\d+)\s*MiB')
                    if ($bm.Success) {
                        $bar = [int]$bm.Groups[1].Value
                        if ($bar -ge 8192) { L INFO "Resizable BAR currently ON (BAR1 = $bar MiB)" }
                        else { L INFO "Resizable BAR currently OFF (BAR1 = $bar MiB)" }
                    } else { L INFO "Resizable BAR current state: BAR1 was not reported by nvidia-smi" }
                } catch { L INFO "Resizable BAR current state: unavailable" }
            } else { L INFO "Resizable BAR current state: nvidia-smi not available" }
            if (-not $driverLoaded) {
                $dll = Test-Path -LiteralPath (Join-Path $env:SystemRoot 'System32\nvapi64.dll')
                $devOk = @((Get-PnpDevice -Class Display -ErrorAction SilentlyContinue) | Where-Object { $_.InstanceId -match 'VEN_10DE' -and $_.Status -eq 'OK' }).Count -gt 0
                if ($dll -and $devOk) { $driverLoaded = $true }
            }
            if (-not $driverLoaded) {
                P 100 "Driver not loaded"
                L WARNING "NVIDIA driver is not loaded (nvidia-smi failed, and nvapi64.dll or the NVIDIA device is not ready) - Profile Inspector skipped so it does not hang on the no-driver dialog. Reboot after a driver install, then run this task again."
                return
            }
            # Setting IDs / values from nvidiaProfileInspector CustomSettingNames.xml + NVIDIA NvApiDriverSettings.h.
            # Dword values are decimal in .nip files. The Qword rBAR size limit is the decimal form of the hex preset (NPI ImportExportUitl ulong.Parse / ToString).
            # Windows power plan is the separate "Power Plan - Gaming (Ultimate Performance)" task (Ultimate Performance, or High Performance when Ultimate is unavailable). Not duplicated here.
            $wanted = [ordered]@{
                0x1074C972 = @('Antialiasing - FXAA Enabled', 0)                    # Off
                0x107D639D = @('Antialiasing - Gamma Correction', 0)                # Off
                0x107EFC5B = @('Antialiasing - Mode', 0)                            # Application-controlled
                0x10D48A85 = @('Antialiasing - Transparency Supersampling', 0)      # Off
                0x10FC2D9C = @('Antialiasing - Transparency Multisampling', 0)      # Off
                0x0098C1AC = @('Antialiasing - MFAA Enabled', 0)                    # Off
                0x10D2BB16 = @('Anisotropic Filtering - Mode', 0)                   # Application-controlled
                0x0019BB68 = @('Texture Filtering - Negative LOD bias', 0)          # Allow
                0x00E73211 = @('Anisotropic Filter - Sample Optimization', 1)       # On
                0x00CE2691 = @('Texture Filtering - Quality', 20)                   # 0x14 = High performance
                0x002ECAF2 = @('Texture Filtering - Trilinear Optimization', 1)     # 1 = Off (setting is "disable trilinear slope")
                0x0064B541 = @('Preferred Refreshrate', 1)                          # Highest available
                0x007BA09E = @('Maximum Pre-Rendered Frames', 0)                    # Use the 3D application setting (Low Latency Mode Off)
                0x0005F543 = @('Ultra Low Latency - CPL State', 0)                  # Off
                0x10835000 = @('Ultra Low Latency - Enabled', 0)                    # Off
                0x1057EB71 = @('Power Management - Mode', 1)                        # PREFERRED_PSTATE_PREFER_MAX (0x1057EB71 = 1)
                0x10835002 = @('Frame Rate Limiter V3', 0)                          # Max frame rate: Off
                0x10835005 = @('Frame Rate Limiter - Background Application', 0)   # Off
                0x00667329 = @('Ambient Occlusion - Setting', 0)                    # Off
                0x20C1221E = @('Threaded Optimization', 1)                          # On
                0x00A879CF = @('Vertical Sync', 138504007)                          # VSYNCMODE_FORCEOFF = 0x08416747
                0x1094F157 = @('G-SYNC - Global Feature', 0)                        # VRRFEATUREINDICATOR_DISABLED
                0x1094F1F7 = @('G-SYNC - Global Mode', 0)                           # VRRREQUESTSTATE_DISABLED (GSYNC - Global Mode Off)
                0x1194F158 = @('G-SYNC - Application Mode', 0)                      # VRR_MODE_DISABLED
                0x10A879CF = @('G-SYNC - Application State', 1)                     # VRR_APP_OVERRIDE_FORCE_OFF (Allow is 0)
                0x00AC8497 = @('Shader Cache - Cache Size', 4294967295)             # 0xFFFFFFFF = Unlimited
                0x10111133 = @('Virtual Reality pre-rendered frames', 1)            # 1
                0x20FDD1F9 = @('Triple Buffering', 0)                               # Off
                0x000F00BA = @('rBAR - Enable', 1)                                  # Enabled
                0x000BFA21 = @('rBAR - Enable v2', 2)                               # Enabled (driver 616.56+: uses all rBAR settings; 0 turns them all off)
                0x000F00BB = @('rBAR - Options', 1)                                 # option bitfield; CSN lists no enum, 1 is the usual enable value
                0x000F00FF = @('rBAR - Size Limit', '1073741824', 'Qword')          # 0x0000000040000000 = 1 GiB (NPI default for whitelisted games)
            }
            $docs = Join-Path ([Environment]::GetFolderPath('MyDocuments')) 'CleanWindows'
            if (-not (Test-Path -LiteralPath $docs)) { New-Item -ItemType Directory -Path $docs -Force | Out-Null }

            P 5 "Looking up the latest NVIDIA Profile Inspector release"
            [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
            $urls = @()
            try {
                $rel = Invoke-RestMethod -Uri 'https://api.github.com/repos/Orbmu2k/nvidiaProfileInspector/releases/latest' -Headers @{ 'User-Agent' = 'CleanWindows' } -UseBasicParsing -ErrorAction Stop
                $asset = @($rel.assets | Where-Object { $_.name -like '*.zip' } | Select-Object -First 1)
                if ($asset.Count -gt 0) { $urls += $asset[0].browser_download_url; L INFO "Profile Inspector release: $($rel.tag_name) ($($asset[0].name))" }
            } catch { L INFO "GitHub API unavailable: $($_.Exception.Message)" }
            $urls += 'https://github.com/Orbmu2k/nvidiaProfileInspector/releases/latest/download/nvidiaProfileInspector.zip'
            $zip = Join-Path $tempDir 'nvidiaProfileInspector.zip'
            $dir = Join-Path $tempDir 'nvidiaProfileInspector'
            Get-FileAny $urls $zip 10 40
            P 42 "Extracting"
            if (Test-Path -LiteralPath $dir) { Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue }
            Expand-Archive -LiteralPath $zip -DestinationPath $dir -Force
            $exe = Get-ChildItem -LiteralPath $dir -Recurse -Filter 'nvidiaProfileInspector.exe' -ErrorAction SilentlyContinue | Select-Object -First 1
            if (-not $exe) { L WARNING "nvidiaProfileInspector.exe not found in the downloaded archive - skipped"; P 100 "Failed"; return }
            $exeDir = Split-Path -Parent $exe.FullName

            # A no-driver dialog keeps nvidiaProfileInspector.exe alive; the timeout kills the process tree.
            $killProc = {
                param($proc)
                if (-not $proc) { return }
                try {
                    if (-not $proc.HasExited) { Invoke-Native 'taskkill.exe' @('/F', '/T', '/PID', "$($proc.Id)") | Out-Null }
                } catch { }
                try { if (-not $proc.HasExited) { $proc.Kill() } } catch { }
            }
            # Export of the current customized profiles (-exportCustomized writes CustomProfiles_<date>.nip next to the exe):
            # used both as a backup and to read the current Base Profile values (check before apply)
            $export = {
                Get-ChildItem -LiteralPath $exeDir -Filter 'CustomProfiles_*.nip' -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue
                $pr = Start-Process -FilePath $exe.FullName -ArgumentList '-exportCustomized' -WorkingDirectory $exeDir -PassThru -WindowStyle Hidden
                if (-not $pr.WaitForExit(90000)) { & $killProc $pr; return $null }
                Get-ChildItem -LiteralPath $exeDir -Filter 'CustomProfiles_*.nip' -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 1
            }
            # NPI exports UTF-16 (BOM). Reading that as UTF-8 makes the XML parse fail and the check look empty.
            $readBase = {
                param($file)
                $cur = @{}
                if (-not $file) { return $cur }
                try {
                    $bytes = [IO.File]::ReadAllBytes($file.FullName)
                    $text = $null
                    if ($bytes.Length -ge 2 -and $bytes[0] -eq 0xFF -and $bytes[1] -eq 0xFE) {
                        $text = [Text.Encoding]::Unicode.GetString($bytes)
                    } elseif ($bytes.Length -ge 2 -and $bytes[0] -eq 0xFE -and $bytes[1] -eq 0xFF) {
                        $text = [Text.Encoding]::BigEndianUnicode.GetString($bytes)
                    } elseif ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) {
                        $text = [Text.Encoding]::UTF8.GetString($bytes)
                    } else {
                        $nulls = 0
                        $n = [Math]::Min(64, $bytes.Length)
                        for ($i = 1; $i -lt $n; $i += 2) { if ($bytes[$i] -eq 0) { $nulls++ } }
                        if ($nulls -ge 8) { $text = [Text.Encoding]::Unicode.GetString($bytes) }
                        else {
                            $asUtf8 = [Text.Encoding]::UTF8.GetString($bytes)
                            if ($asUtf8 -match 'encoding\s*=\s*"utf-16"') { $text = [Text.Encoding]::Unicode.GetString($bytes) }
                            else { $text = $asUtf8 }
                        }
                    }
                    $text = $text.TrimStart([char]0xFEFF)
                    [xml]$x = $text
                    foreach ($pf in @($x.ArrayOfProfile.Profile)) {
                        if ($pf.ProfileName -ne 'Base Profile') { continue }
                        foreach ($st in @($pf.Settings.ProfileSetting)) { $cur[[uint32]$st.SettingID] = ([string]$st.SettingValue).Trim() }
                    }
                } catch { }
                return $cur
            }
            P 50 "Reading the current Base Profile"
            $before = & $export
            $cur = & $readBase $before
            if ($before) {
                $bk = Join-Path $docs 'CleanWindows-NvidiaProfiles-Backup.nip'
                if (-not (Test-Path -LiteralPath $bk)) { Copy-Item -LiteralPath $before.FullName -Destination $bk -Force; L INFO "Backup of the original customized NVIDIA profiles: $bk" }
                else { L INFO "Original NVIDIA profiles backup already exists (kept): $bk" }
            } else { L INFO "Could not export the current NVIDIA profiles (no backup, state check falls back to the marker)" }

            $sig = (@($wanted.Keys | ForEach-Object { '{0:X8}={1}' -f $_, $wanted[$_][1] }) -join ';')
            $marker = 'HKCU:\Software\CleanWindows'
            $todo = @($wanted.Keys | Where-Object { -not $cur.ContainsKey([uint32]$_) -or $cur[[uint32]$_] -ne [string]$wanted[$_][1] })
            if ($before -and $todo.Count -eq 0) {
                foreach ($k in $wanted.Keys) { Add-Same }
                Set-Reg $marker 'NvidiaProfileApplied' $sig 'String'
                P 100 "Already applied"; L SUCCESS "NVIDIA Base Profile settings already applied - skipped"; return
            }
            if (-not $before) {
                $m = $null
                try { $m = (Get-ItemProperty -LiteralPath $marker -Name 'NvidiaProfileApplied' -ErrorAction Stop).NvidiaProfileApplied } catch { }
                if ($m -eq $sig) { Add-Same; P 100 "Already applied"; L SUCCESS "NVIDIA Base Profile settings already applied (marker) - skipped"; return }
            }

            P 65 "Writing the .nip file"
            $sb = New-Object System.Text.StringBuilder
            [void]$sb.AppendLine('<?xml version="1.0" encoding="utf-16"?>')
            [void]$sb.AppendLine('<ArrayOfProfile>')
            [void]$sb.AppendLine('  <Profile>')
            [void]$sb.AppendLine('    <ProfileName>Base Profile</ProfileName>')
            [void]$sb.AppendLine('    <Executeables />')
            [void]$sb.AppendLine('    <Settings>')
            foreach ($k in $wanted.Keys) {
                $vtype = 'Dword'
                if ($wanted[$k].Count -ge 3 -and $wanted[$k][2]) { $vtype = [string]$wanted[$k][2] }
                [void]$sb.AppendLine('      <ProfileSetting>')
                [void]$sb.AppendLine("        <SettingNameInfo>$($wanted[$k][0])</SettingNameInfo>")
                [void]$sb.AppendLine("        <SettingID>$([uint32]$k)</SettingID>")
                [void]$sb.AppendLine("        <SettingValue>$($wanted[$k][1])</SettingValue>")
                [void]$sb.AppendLine("        <ValueType>$vtype</ValueType>")
                [void]$sb.AppendLine('      </ProfileSetting>')
            }
            [void]$sb.AppendLine('    </Settings>')
            [void]$sb.AppendLine('  </Profile>')
            [void]$sb.AppendLine('</ArrayOfProfile>')
            $nip = Join-Path $tempDir 'CleanWindows-NvidiaGaming.nip'
            [IO.File]::WriteAllText($nip, $sb.ToString(), [Text.Encoding]::Unicode)
            Copy-Item -LiteralPath $nip -Destination (Join-Path $docs 'CleanWindows-NvidiaGaming.nip') -Force

            # -silentImport = no UI; -mergeImport = only these settings change (default silent mode REPLACES the whole profile)
            P 75 "Importing into the NVIDIA driver (silent merge)"
            $pr = Start-Process -FilePath $exe.FullName -ArgumentList @('-silentImport', '-mergeImport', "`"$nip`"") -WorkingDirectory $exeDir -PassThru -WindowStyle Hidden
            if (-not $pr.WaitForExit(120000)) { & $killProc $pr; L WARNING "NVIDIA Profile Inspector import timed out"; P 100 "Failed"; return }

            P 88 "Verifying"
            $after = & $readBase (& $export)
            $bad = @($wanted.Keys | Where-Object { $after[[uint32]$_] -ne [string]$wanted[$_][1] })
            if ($after.Count -gt 0 -and $bad.Count -eq 0) {
                foreach ($k in $todo) { Add-Changed }
                foreach ($k in @($wanted.Keys | Where-Object { $todo -notcontains $_ })) { Add-Same }
                Set-Reg $marker 'NvidiaProfileApplied' $sig 'String'
                P 100 "Done"; L SUCCESS "NVIDIA Base Profile: gaming profile applied ($($wanted.Count) settings, $($todo.Count) changed)"
            } elseif ($after.Count -eq 0) {
                Add-Changed; Set-Reg $marker 'NvidiaProfileApplied' $sig 'String'
                P 100 "Done"; L WARNING "NVIDIA settings imported (exit code $($pr.ExitCode)) but could not be read back - check them in NVIDIA Profile Inspector"
            } else {
                P 100 "Partial"; L WARNING ("NVIDIA settings not confirmed after import: " + (@($bad | ForEach-Object { $wanted[$_][0] }) -join ', '))
            }
        } catch { L WARNING "NVIDIA Profile Inspector settings failed: $($_.Exception.Message)" }
    } },

    # Sound: Windows spatial audio format OFF + no automatic volume ducking during calls
    @{ Name = "Sound - Disable Windows Spatial Audio"; Script = {
        param($tempDir)
        try {
            $base = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\MMDevices\Audio\Render'
            $name = '{1da5d803-d492-4edd-8c23-e0c0ffee7f0e},5'      # device spatial format (empty = Off)
            P 0 "Listing playback devices"
            $eps = @(Get-ChildItem -LiteralPath $base -ErrorAction SilentlyContinue)
            $changed = 0; $denied = 0; $already = 0
            $i = 0
            foreach ($ep in $eps) {
                $i++
                $fx = "$($ep.PSPath)\FxProperties"
                $cur = $null
                try { $cur = (Get-ItemProperty -LiteralPath $fx -Name $name -ErrorAction Stop).$name } catch { }
                if ($cur) {
                    try { Set-ItemProperty -LiteralPath $fx -Name $name -Value '' -Type String -ErrorAction Stop; $changed++; Add-Changed; L INFO "Spatial audio turned OFF for endpoint $($ep.PSChildName)" }
                    catch { $denied++ }
                } else { $already++; Add-Same }
                P (5 + [int](70 * $i / [Math]::Max(1, $eps.Count))) "Device $i/$($eps.Count)"
            }
            L INFO "Spatial audio: $changed device(s) switched OFF, $already already OFF, $denied protected"
            if ($denied -gt 0) { L WARNING "Windows protects $denied audio device key(s): set Settings > System > Sound > (device) > Spatial audio = Off manually for those" }

            # Communications behavior: "Do nothing" (Discord no longer lowers the game volume)
            P 85 "Communications ducking off"
            Set-Reg 'HKCU:\Software\Microsoft\Multimedia\Audio' 'UserDuckingPreference' 3
            P 100 "Done"
            L SUCCESS "Windows spatial sound disabled ($changed device(s) changed, $already already off)"
        } catch { L ERROR "Spatial audio step failed: $($_.Exception.Message)" }
    } },

    # Network adapter: gaming optimization (IPv4)
    @{ Name = "Network Optimization (Gaming IPv4)"; Script = {
        param($tempDir)
        try {
            P 0 "Detecting network adapters"
            $adapters = @(Get-NetAdapter -Physical -ErrorAction SilentlyContinue | Where-Object { $_.Status -eq 'Up' })
            if ($adapters.Count -eq 0) { L WARNING "No active physical network adapter found - per-adapter tweaks skipped" }
            foreach ($a in $adapters) { L INFO "Adapter: $($a.Name) | $($a.InterfaceDescription) | $($a.LinkSpeed)" }

            # ---- 1) Global TCP/IP stack ----
            $netsh = @(
                'int tcp set global autotuninglevel=normal',
                'int tcp set global rss=enabled',
                'int tcp set global ecncapability=disabled',
                'int tcp set global timestamps=disabled',
                'int tcp set global rsc=disabled',
                'int tcp set global nonsackrttresiliency=disabled',
                'int tcp set heuristics disabled',
                'int teredo set state disabled',
                'int 6to4 set state disabled',
                'int isatap set state disabled'
            )
            $i = 0
            foreach ($cmd in $netsh) {
                $i++
                $r = Invoke-Native netsh.exe ($cmd -split ' ')
                if ($r.Code -eq 0) { L INFO "netsh $cmd" } else { L INFO "netsh not applied ($cmd): $($r.Out.Trim())" }
                P (2 + [int](23 * $i / $netsh.Count)) "TCP setting $i/$($netsh.Count)"
            }

            # ---- 2) Registry: connections, IPv4 priority, QoS ----
            $items = @(
                @('HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip\Parameters', 'TcpTimedWaitDelay', 30),
                @('HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip6\Parameters', 'DisabledComponents', 32),   # IPv4 preferred over IPv6 (IPv6 stays enabled)
                @('HKLM:\SOFTWARE\Policies\Microsoft\Windows\Psched', 'NonBestEffortLimit', 0),
                @('HKLM:\SOFTWARE\Policies\Microsoft\Windows NT\DNSClient', 'EnableMulticast', 0),                 # LLMNR OFF
                @('HKLM:\SYSTEM\CurrentControlSet\Services\Dnscache\Parameters', 'EnableMDNS', 0)                    # mDNS OFF
            )
            foreach ($it in $items) { try { Set-Reg $it[0] $it[1] $it[2] } catch { L INFO "Skipped: $($it[1])" } }
            P 30 "Registry tweaks done"

            # ---- 3) Per adapter: Nagle's algorithm OFF, offloads / power saving OFF ----
            $props = @(
                @('*FlowControl', 0), @('*InterruptModeration', 0), @('*EEE', 0), @('EEE', 0), @('EnableGreenEthernet', 0),
                @('GreenEthernet', 0), @('PowerSavingMode', 0), @('AutoPowerSaveModeEnabled', 0), @('ULPMode', 0),
                @('AdvancedEEE', 0), @('EEELinkAdvertisement', 0), @('*LsoV2IPv4', 0), @('*RscIPv4', 0), @('*SelectiveSuspend', 0),
                @('*WakeOnMagicPacket', 0), @('*WakeOnPattern', 0), @('*PMARPOffload', 0), @('*PMNSOffload', 0), @('*PriorityVLANTag', 0)
            )
            $adapterChanged = $false
            $n = 0
            foreach ($a in $adapters) {
                $n++
                $k = "HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip\Parameters\Interfaces\$($a.InterfaceGuid)"
                foreach ($kv in @(@('TcpAckFrequency', 1), @('TCPNoDelay', 1), @('TcpDelAckTicks', 0))) {
                    try { Set-Reg $k $kv[0] $kv[1] } catch { L INFO "Skipped Nagle setting $($kv[0]) on $($a.Name)" }
                }
                L INFO "Nagle algorithm disabled on $($a.Name)"
                foreach ($pr in $props) {
                    try {
                        $ap = Get-NetAdapterAdvancedProperty -Name $a.Name -RegistryKeyword $pr[0] -ErrorAction SilentlyContinue
                        if ($ap -and [string](@($ap.RegistryValue)[0]) -eq [string]$pr[1]) { Add-Same }
                        elseif ($ap) {
                            $adapterChanged = $true; Add-Changed
                            Set-NetAdapterAdvancedProperty -Name $a.Name -RegistryKeyword $pr[0] -RegistryValue ([string]$pr[1]) -NoRestart -ErrorAction Stop
                            L INFO "$($a.Name): $($pr[0]) = $($pr[1])"
                        }
                    } catch { L INFO "$($a.Name): $($pr[0]) not changed" }
                }
                try { Set-NetAdapterPowerManagement -Name $a.Name -AllowComputerToTurnOffDevice Disabled -ErrorAction Stop; L INFO "$($a.Name): power-off to save energy disabled" } catch { }
                P (30 + [int](45 * $n / [Math]::Max(1, $adapters.Count))) "Adapter $n/$($adapters.Count)"
            }

            # ---- 3b) Useless bindings / protocols (the "This connection uses the following items" list) ----
            P 75 "Unbinding unused protocols"
            $disableIPv6 = $true     # $false to keep IPv6 on the adapter
            $bindings = @('ms_msclient', 'ms_server', 'ms_pacer', 'ms_lldp', 'ms_lltdio', 'ms_rspndr')
            #   ms_msclient = Client for Microsoft Networks | ms_server = File and Printer Sharing
            #   ms_pacer = QoS Packet Scheduler | ms_lldp / ms_lltdio / ms_rspndr = LLDP, network topology discovery
            if ($disableIPv6) { $bindings += 'ms_tcpip6' }
            foreach ($a in $adapters) {
                foreach ($comp in $bindings) {
                    $bd = Get-NetAdapterBinding -Name $a.Name -ComponentID $comp -ErrorAction SilentlyContinue
                    if ($bd -and -not $bd.Enabled) { Add-Same; continue }
                    try { Disable-NetAdapterBinding -Name $a.Name -ComponentID $comp -ErrorAction Stop; $adapterChanged = $true; Add-Changed; L INFO "$($a.Name): binding $comp disabled" }
                    catch { L INFO "$($a.Name): binding $comp unchanged" }
                }
                try { Set-DnsClient -InterfaceIndex $a.ifIndex -RegisterThisConnectionsAddress $false -ErrorAction Stop; L INFO "$($a.Name): DNS self-registration off" } catch { }
                try { Set-NetAdapterPowerManagement -Name $a.Name -WakeOnMagicPacket Disabled -WakeOnPattern Disabled -ErrorAction Stop; L INFO "$($a.Name): Wake-on-LAN off" } catch { }
            }
            # NetBIOS over TCP/IP disabled
            foreach ($c in @(Get-CimInstance Win32_NetworkAdapterConfiguration -ErrorAction SilentlyContinue | Where-Object { $_.IPEnabled -and ($adapters.ifIndex -contains $_.InterfaceIndex) })) {
                if ($c.TcpipNetbiosOptions -eq 2) { Add-Same; continue }
                try { Invoke-CimMethod -InputObject $c -MethodName SetTcpipNetbios -Arguments @{ TcpipNetbiosOptions = [uint32]2 } -ErrorAction Stop | Out-Null; L INFO "NetBIOS over TCP/IP disabled on $($c.Description)" } catch { }
            }
            P 77 "Protocols unbound"

            # ---- 4) Restart the adapters to apply (a few seconds of disconnection) ----
            P 78 "Restarting adapters"
            if (-not $adapterChanged) { L INFO "No adapter setting changed - adapters not restarted" }
            foreach ($a in @($adapters | Where-Object { $adapterChanged })) {
                try {
                    Restart-NetAdapter -Name $a.Name -Confirm:$false -ErrorAction Stop
                    for ($w = 0; $w -lt 40; $w++) { if ((Get-NetAdapter -Name $a.Name -ErrorAction SilentlyContinue).Status -eq 'Up') { break }; Start-Sleep -Seconds 1 }
                } catch { L INFO "Adapter $($a.Name) will apply the changes at next reboot" }
            }
            P 100 "Done"
            L SUCCESS "Network optimized for gaming (IPv4): unused protocols unbound, Nagle off, RSC/LSO off, no power saving, TCP stack tuned"
        } catch { L ERROR "Network optimization failed: $($_.Exception.Message)" }
    } },

    # Windows services useless for gaming: stopped + disabled (REVERSIBLE: a restore script is generated)
    @{ Name = "Services Optimization (Gaming)"; Script = {
        param($tempDir)
        try {
            P 0 "Preparing service list"
            # Disabled services (Start = 4). Nothing is deleted: everything can be restored with the script generated in Documents.
            $services = @(
                # Telemetry / diagnostics / reporting
                'DiagTrack', 'dmwappushservice', 'WerSvc', 'wercplsupport', 'PcaSvc', 'DPS', 'WdiServiceHost', 'WdiSystemHost',
                'diagnosticshub.standardcollector.service', 'GraphicsPerfSvc', 'webthreatdefsvc',
                # Printing / fax / scanner
                'Spooler', 'PrintNotify', 'Fax', 'stisvc',
                # Maps, location, sensors, phone, mixed reality
                'MapsBroker', 'lfsvc', 'PhoneSvc', 'SensorDataService', 'SensrSvc', 'SensorService', 'tzautoupdate', 'SmsRouter',
                'MixedRealityOpenXRSvc', 'perceptionsimulation', 'spectrum', 'SharedRealitySvc', 'WalletService', 'SEMgrSvc',
                # Network / sharing / remote access
                'LanmanServer', 'lmhosts', 'lltdsvc', 'upnphost', 'SharedAccess', 'icssvc', 'WinRM', 'WebClient', 'RpcLocator',
                'SessionEnv', 'TermService', 'UmRdpService', 'RemoteRegistry', 'WMPNetworkSvc', 'TapiSrv',
                'PNRPsvc', 'p2psvc', 'p2pimsvc', 'PNRPAutoReg', 'CscService', 'workfolderssvc',
                # Smart cards / enterprise / misc
                'SCardSvr', 'ScDeviceEnum', 'SCPolicySvc', 'CertPropSvc', 'EntAppSvc', 'AppVClient', 'UevAgentService', 'embeddedmode',
                'WpcMonSvc', 'Wecsvc', 'wisvc', 'RetailDemo', 'TrkWks', 'AJRouter', 'ALG', 'SDRSVC',
                # Xbox (already uninstalled by the Xbox task, make sure they stay off)
                'XblAuthManager', 'XblGameSave', 'XboxGipSvc', 'XboxNetApiSvc'
            )
            # "Per-user" services: disable the template (takes effect at next sign-in)
            $perUser = @('OneSyncSvc', 'UserDataSvc', 'UnistoreSvc', 'PimIndexMaintenanceSvc', 'MessagingService',
                         'PrintWorkflowUserSvc', 'BcastDVRUserService', 'AarSvc', 'webthreatdefusersvc')

            # SysMain (Superfetch): useless on SSD, kept on HDD
            $ssd = $false
            try {
                $disk = Get-Partition -DriveLetter C -ErrorAction Stop | Get-Disk -ErrorAction Stop
                $pd = Get-PhysicalDisk -ErrorAction Stop | Where-Object { [int]$_.DeviceId -eq $disk.Number }
                if ($pd.MediaType -eq 'SSD') { $ssd = $true }
            } catch { }
            if ($ssd) { $services += 'SysMain'; L INFO "System drive is an SSD: SysMain (Superfetch) disabled" } else { L INFO "System drive type not SSD/unknown: SysMain left as is" }

            # Original Start values are kept in a JSON baseline: recorded on the first run only, never overwritten,
            # so the restore script stays complete even after re-runs.
            $docs = Join-Path ([Environment]::GetFolderPath('MyDocuments')) 'CleanWindows'
            if (-not (Test-Path -LiteralPath $docs)) { New-Item -ItemType Directory -Path $docs -Force | Out-Null }
            $baseFile = Join-Path $docs 'CleanWindows-ServicesBaseline.json'
            $restore = Join-Path $docs 'CleanWindows-RestoreServices.ps1'
            $base = [ordered]@{}
            if (Test-Path -LiteralPath $baseFile) {
                try { (Get-Content -LiteralPath $baseFile -Raw | ConvertFrom-Json).PSObject.Properties | ForEach-Object { $base[$_.Name] = [int]$_.Value } } catch { L WARNING "Could not read $baseFile" }
            }
            # Salvage values from a restore script written by an older version
            if (Test-Path -LiteralPath $restore) {
                foreach ($line in @(Get-Content -LiteralPath $restore -ErrorAction SilentlyContinue)) {
                    if ($line -match "Services\\([^'\\]+)' -Name 'Start' -Value (\d+)") { if (-not $base.Contains($Matches[1])) { $base[$Matches[1]] = [int]$Matches[2] } }
                }
            }
            $changed = 0; $absent = 0; $already = 0; $failed = 0
            $all = @($services) + @($perUser)
            $i = 0
            foreach ($s in $all) {
                $i++
                $k = "HKLM:\SYSTEM\CurrentControlSet\Services\$s"
                if (-not (Test-Path -LiteralPath $k)) { $absent++ }
                else {
                    $orig = $null
                    try { $orig = (Get-ItemProperty -LiteralPath $k -Name 'Start' -ErrorAction Stop).Start } catch { }
                    if ($null -ne $orig -and -not $base.Contains($s)) { $base[$s] = [int]$orig }
                    if ($orig -eq 4 -or $null -eq $orig) { $already++; Add-Same }
                    else {
                        if ($perUser -notcontains $s) { Invoke-Native sc.exe @('stop', $s) | Out-Null }
                        $ok = $false
                        try { Set-Reg $k 'Start' 4; $ok = $true } catch { }
                        if (-not $ok) { $r = Invoke-Native sc.exe @('config', $s, 'start=', 'disabled'); if ($r.Code -eq 0) { $ok = $true } }
                        if ($ok) { $changed++; Add-Changed; L INFO "Service disabled: $s (was Start=$orig)" }
                        else { $failed++; L INFO "Service protected, not changed: $s" }
                    }
                }
                P (3 + [int](85 * $i / $all.Count)) "Service $i/$($all.Count)"
            }

            # Windows Search: set to manual start (Start menu search still works, but the indexer no longer runs all the time)
            P 90 "Windows Search -> manual"
            $ws = 'HKLM:\SYSTEM\CurrentControlSet\Services\WSearch'
            if (Test-Path -LiteralPath $ws) {
                try {
                    $o = (Get-ItemProperty -LiteralPath $ws -Name 'Start').Start
                    if (-not $base.Contains('WSearch')) { $base['WSearch'] = [int]$o }
                    if ($o -eq 2) { Set-Reg $ws 'Start' 3; Set-Reg $ws 'DelayedAutostart' 0; L INFO "WSearch set to manual" }
                } catch { }
            }

            # Re-enable services needed by Win+P / Cast / Nearby sharing if an older version disabled them
            P 93 "Re-enabling Win+P / Cast services"
            foreach ($fix in @(@('CDPSvc', 2), @('CDPUserSvc', 2), @('DevicesFlowUserSvc', 3), @('WFDSConMgrSvc', 3))) {
                $fk = "HKLM:\SYSTEM\CurrentControlSet\Services\$($fix[0])"
                if (Test-Path -LiteralPath $fk) {
                    try {
                        if ((Get-ItemProperty -LiteralPath $fk -Name 'Start' -ErrorAction Stop).Start -eq 4) {
                            Set-Reg $fk 'Start' $fix[1]; L INFO "Service re-enabled (Win+P/Cast): $($fix[0]) -> Start=$($fix[1])"
                        }
                    } catch { L INFO "Could not re-enable $($fix[0])" }
                }
            }

            # Baseline + restore script (generated from the merged baseline, never emptied by a re-run)
            try { ($base | ConvertTo-Json) | Set-Content -LiteralPath $baseFile -Encoding UTF8 } catch { L WARNING "Could not write $baseFile" }
            $backup = New-Object 'System.Collections.Generic.List[string]'
            $backup.Add('# Restores the services changed by All-In-One Clean Windows (run as administrator, then reboot)')
            foreach ($name in $base.Keys) {
                if ($base[$name] -eq 4) { continue }
                $backup.Add("Set-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Services\$name' -Name 'Start' -Value $($base[$name])")
            }
            try { Set-Content -LiteralPath $restore -Value $backup -Encoding UTF8; L INFO "Restore script written: $restore ($($backup.Count - 1) service(s))" } catch { L WARNING "Could not write the restore script" }

            P 100 "Done"
            L SUCCESS "Services: $changed disabled, $already already off, $absent not present, $failed protected. Restore script: Documents\CleanWindows\CleanWindows-RestoreServices.ps1. Reboot to apply fully"
        } catch { L ERROR "Services optimization failed: $($_.Exception.Message)" }
    } },

    # Startup programs: everything disabled except peripherals / audio / RTSS (reversible via Task Manager > Startup)
    @{ Name = "Startup Programs + Scheduled Tasks (Minimal)"; Script = {
        param($tempDir)
        try {
            # Keep: peripheral software (mouse/keyboard/headset), Realtek audio, RTSS (FPS counter)
            $keep = 'Logitech|LGHUB|Razer|Synapse|Corsair|iCUE|SteelSeries|Wooting|Realtek|RtkAud|RTHDVCPL|RTSS'
            $disabledBytes = [byte[]](3,0,0,0,0,0,0,0,0,0,0,0)    # same value Task Manager uses ("Disabled")
            $approved = 'SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved'
            $targets = @(
                @{ Run = 'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run';                      Ap = "HKCU:\$approved\Run" },
                @{ Run = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run';                      Ap = "HKLM:\$approved\Run" },
                @{ Run = 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Run';          Ap = "HKLM:\$approved\Run32" }
            )
            # Already disabled in Task Manager? (StartupApproved value whose first byte is odd = disabled)
            function Test-StartupDisabled {
                param($Ap, $Name)
                try { $v = (Get-ItemProperty -LiteralPath $Ap -Name $Name -ErrorAction Stop).$Name; return ($v -is [byte[]] -and $v.Length -gt 0 -and ($v[0] -band 1)) } catch { return $false }
            }
            $count = 0; $kept = 0
            P 0 "Scanning startup entries"
            foreach ($tg in $targets) {
                $props = @()
                try { $props = @((Get-ItemProperty -LiteralPath $tg.Run -ErrorAction Stop).PSObject.Properties | Where-Object { $_.Name -notmatch '^PS(Path|ParentPath|ChildName|Drive|Provider)$' }) } catch { }
                foreach ($pr in $props) {
                    if ($pr.Name -match $keep -or [string]$pr.Value -match $keep) { $kept++; L INFO "Startup kept: $($pr.Name)"; continue }
                    if (Test-StartupDisabled $tg.Ap $pr.Name) { Add-Same; continue }
                    try { Set-Reg $tg.Ap $pr.Name $disabledBytes 'Binary'; $count++; L INFO "Startup disabled: $($pr.Name)" } catch { L INFO "Startup entry protected: $($pr.Name)" }
                }
            }
            P 30 "Startup folders"
            $folders = @(
                @{ Dir = "$env:APPDATA\Microsoft\Windows\Start Menu\Programs\Startup";           Ap = "HKCU:\$approved\StartupFolder" },
                @{ Dir = "$env:ProgramData\Microsoft\Windows\Start Menu\Programs\StartUp";       Ap = "HKLM:\$approved\StartupFolder" }
            )
            foreach ($fd in $folders) {
                foreach ($f in @(Get-ChildItem -LiteralPath $fd.Dir -File -ErrorAction SilentlyContinue | Where-Object { $_.Name -ne 'desktop.ini' })) {
                    if ($f.Name -match $keep) { $kept++; continue }
                    if (Test-StartupDisabled $fd.Ap $f.Name) { Add-Same; continue }
                    try { Set-Reg $fd.Ap $f.Name $disabledBytes 'Binary'; $count++; L INFO "Startup folder item disabled: $($f.Name)" } catch { }
                }
            }
            L INFO "Startup entries disabled: $count (kept: $kept)"

            # Useless telemetry / diagnostic / sync scheduled tasks (some are protected by Windows: skipped)
            P 45 "Scheduled tasks"
            $tasks = @(
                @('\Microsoft\Windows\Application Experience\', '*'),
                @('\Microsoft\Windows\Customer Experience Improvement Program\', '*'),
                @('\Microsoft\Windows\DiskDiagnostic\', 'Microsoft-Windows-DiskDiagnosticDataCollector'),
                @('\Microsoft\Windows\Feedback\Siuf\', '*'),
                @('\Microsoft\Windows\Windows Error Reporting\', 'QueueReporting'),
                @('\Microsoft\Windows\Maps\', '*'),
                @('\Microsoft\Windows\Autochk\', 'Proxy'),
                @('\Microsoft\Windows\Device Information\', '*'),
                @('\Microsoft\Windows\Power Efficiency Diagnostics\', 'AnalyzeSystem'),
                @('\Microsoft\Windows\Shell\', 'FamilySafetyMonitor'),
                @('\Microsoft\Windows\Shell\', 'FamilySafetyRefreshTask'),
                @('\Microsoft\Windows\Windows Media Sharing\', '*'),
                @('\Microsoft\Windows\SettingSync\', '*'),
                @('\Microsoft\Windows\UNP\', '*'),
                @('\Microsoft\Windows\Work Folders\', '*'),
                @('\Microsoft\Windows\RetailDemo\', '*'),
                @('\Microsoft\Windows\WDI\', 'ResolutionHost'),
                @('\Microsoft\Windows\Diagnosis\', 'Scheduled'),
                @('\Microsoft\XblGameSave\', '*')
            )
            $tc = 0; $n = 0
            foreach ($tk in $tasks) {
                $n++
                foreach ($x in @(Get-ScheduledTask -TaskPath $tk[0] -TaskName $tk[1] -ErrorAction SilentlyContinue)) {
                    if ($x.State -eq 'Disabled') { Add-Same; continue }
                    try { Disable-ScheduledTask -TaskPath $x.TaskPath -TaskName $x.TaskName -ErrorAction Stop | Out-Null; $tc++; Add-Changed; L INFO "Scheduled task disabled: $($x.TaskPath)$($x.TaskName)" } catch { }
                }
                P (45 + [int](50 * $n / $tasks.Count)) "Scheduled tasks $n/$($tasks.Count)"
            }
            P 100 "Done"
            L SUCCESS "Startup minimized: $count startup entries disabled ($kept kept: peripherals / audio / RTSS), $tc scheduled tasks disabled. Re-enable any entry in Task Manager > Startup"
        } catch { L ERROR "Startup cleanup failed: $($_.Exception.Message)" }
    } },

    # Fewer processes: svchost grouping + before/after state
    @{ Name = "Process Reduction (svchost grouping)"; Script = {
        param($tempDir)
        try {
            P 0 "Counting processes"
            $before = @(Get-Process -ErrorAction SilentlyContinue).Count
            $svch   = @(Get-Process -Name svchost -ErrorAction SilentlyContinue).Count
            L INFO "Processes now: $before (svchost: $svch)"

            # Windows splits services into one svchost per service when RAM is > 3.5 GB.
            # A threshold above the installed RAM groups them: far fewer svchost processes.
            P 40 "Grouping services into fewer svchost processes"
            $ramKB = [uint64]((Get-CimInstance Win32_ComputerSystem -ErrorAction Stop).TotalPhysicalMemory / 1KB)
            $thr = [int][Math]::Min($ramKB + 1048576, 2147483647)
            Set-Reg 'HKLM:\SYSTEM\CurrentControlSet\Control' 'SvcHostSplitThresholdInKB' $thr
            L INFO "SvcHostSplitThresholdInKB = $thr (RAM: $ramKB KB)"

            P 100 "Done"
            L SUCCESS "svchost grouping enabled (process count drops after reboot: $before processes now, $svch svchost). Disabled services also stop at next boot"
        } catch { L ERROR "Process reduction failed: $($_.Exception.Message)" }
    } },

    # System tweaks: memory, disk, Windows Update drivers
    @{ Name = "System Performance Tweaks (memory, SSD TRIM, driver updates)"; Script = {
        param($tempDir)
        try {
            $ramGB = [math]::Round((Get-CimInstance Win32_ComputerSystem -ErrorAction Stop).TotalPhysicalMemory / 1GB)

            # Memory: compression and page combining are useless with plenty of RAM (less CPU / latency)
            P 20 "Memory management"
            if ($ramGB -ge 24) {
                $mm = $null
                try { $mm = Get-MMAgent -ErrorAction Stop } catch { }
                foreach ($opt in 'MemoryCompression', 'PageCombining') {
                    if ($mm -and $mm.$opt -eq $false) { Add-Same; L INFO "MMAgent: $opt already disabled"; continue }
                    try { $h = @{}; $h[$opt] = $true; Disable-MMAgent @h -ErrorAction Stop; Add-Changed; L INFO "MMAgent: $opt disabled" } catch { L INFO "MMAgent: $opt unchanged" }
                }
            } else { L INFO "RAM below 24 GB: memory compression left enabled" }

            # Disk: TRIM enabled
            P 45 "Disk"
            $q = Invoke-Native fsutil.exe @('behavior', 'query', 'DisableDeleteNotify')
            if ($q.Out -match 'NTFS DisableDeleteNotify\s*=\s*0' -and $q.Out -notmatch 'NTFS DisableDeleteNotify\s*=\s*1') { Add-Same; L INFO "TRIM already enabled" }
            else {
                $r = Invoke-Native fsutil.exe @('behavior', 'set', 'DisableDeleteNotify', '0')
                if ($r.Code -eq 0) { Add-Changed; L INFO "TRIM enabled (DisableDeleteNotify = 0)" }
            }

            # Windows Update: no longer replaces the NVIDIA driver, no forced reboot during a session
            P 60 "Windows Update policy"
            $wu = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate'
            $items = @(
                @($wu, 'ExcludeWUDriversInQualityUpdate', 1),
                @("$wu\AU", 'NoAutoRebootWithLoggedOnUsers', 1),
                @('HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\DriverSearching', 'SearchOrderConfig', 0)
            )
            foreach ($it in $items) { try { Set-Reg $it[0] $it[1] $it[2] } catch { L INFO "Skipped: $($it[1])" } }
            L INFO "Windows Update will no longer install graphics drivers automatically"

            P 100 "Done"
            L SUCCESS "System performance tweaks applied (memory, TRIM, driver updates locked). Reboot recommended"
        } catch { L ERROR "System performance tweaks failed: $($_.Exception.Message)" }
    } },

    # Boot: hypervisor disabled (less overhead, fewer anti-cheat issues) + default system timer
    @{ Name = "Boot Tweaks (hypervisor off, default system timer)"; Script = {
        param($tempDir)
        try {
            P 0 "Reading boot configuration"
            $cur = (Invoke-Native bcdedit.exe @('/enum', '{current}')).Out
            $hv = ($cur -split "`n" | Where-Object { $_ -match 'hypervisorlaunchtype' } | Select-Object -First 1)
            L INFO ("Boot configuration before: " + $(if ($hv) { $hv.Trim() -replace '\s+', ' ' } else { 'hypervisorlaunchtype not set (Windows default)' }))

            P 30 "Disabling hypervisor launch"
            if ($hv -and $hv -match 'hypervisorlaunchtype\s+Off') { Add-Same; L INFO "hypervisorlaunchtype already off" }
            else {
            $r = Invoke-Native bcdedit.exe @('/set', '{current}', 'hypervisorlaunchtype', 'off')
            if ($r.Code -eq 0) { Add-Changed; L INFO "hypervisorlaunchtype = off (WSL2 / Docker / Windows Sandbox / Android apps stop working; revert: bcdedit /set hypervisorlaunchtype auto)" }
            else { L WARNING "bcdedit hypervisorlaunchtype failed: $($r.Out.Trim())" }
            }

            # Timer: make sure no forced HPET is configured (value absent = default Windows behavior, the fastest)
            P 65 "Default system timer"
            foreach ($v in 'useplatformclock', 'useplatformtick') {
                if ($cur -notmatch "(?m)^\s*$v\s") { Add-Same; continue }
                $d = Invoke-Native bcdedit.exe @('/deletevalue', $v)
                if ($d.Code -eq 0) { Add-Changed; L INFO "bcdedit: forced value '$v' removed" }
            }
            P 100 "Done"
            L SUCCESS "Boot tweaks applied (effective after reboot)"
        } catch { L ERROR "Boot tweaks failed: $($_.Exception.Message)" }
    } },

    # Optional Windows features useless for gaming (virtualization, WSL, Sandbox, legacy components)
    @{ Name = "Optional Windows Features Cleanup (Hyper-V / WSL / Sandbox / legacy)"; Timeout = 600; Script = {
        param($tempDir)
        try {
            $candidates = @('Microsoft-Hyper-V-All', 'HypervisorPlatform', 'VirtualMachinePlatform', 'Containers-DisposableClientVM',
                            'Microsoft-Windows-Subsystem-Linux', 'WorkFolders-Client', 'Printing-XPSServices-Features',
                            'SMB1Protocol', 'MicrosoftWindowsPowerShellV2Root', 'Internet-Explorer-Optional-amd64')
            P 0 "Reading optional features (DISM, can take a minute)"
            $feats = @(Get-WindowsOptionalFeature -Online -ErrorAction Stop)
            $todo  = @($feats | Where-Object { $_.State -eq 'Enabled' -and ($candidates -contains $_.FeatureName) })
            L INFO "Optional features currently enabled among the candidates: $($todo.Count)"
            Add-Same (@($feats | Where-Object { ($candidates -contains $_.FeatureName) -and $_.State -ne 'Enabled' }).Count)
            $i = 0; $ok = 0; $reboot = $false
            foreach ($f in $todo) {
                $i++
                P (10 + [int](85 * $i / $todo.Count)) "Disabling $($f.FeatureName)"
                try {
                    $r = Disable-WindowsOptionalFeature -Online -FeatureName $f.FeatureName -NoRestart -ErrorAction Stop
                    $ok++; Add-Changed
                    if ($r.RestartNeeded) { $reboot = $true }
                    L INFO "Feature disabled: $($f.FeatureName)"
                } catch { L WARNING "Could not disable $($f.FeatureName): $($_.Exception.Message.Split("`n")[0])" }
            }
            P 100 "Done"
            L SUCCESS "Optional features: $ok disabled$(if ($reboot) { ' (reboot required)' })"
        } catch { L ERROR "Optional features cleanup failed: $($_.Exception.Message)" }
    } },

    # Devices: Windows no longer cuts power to USB ports / mouse / keyboard / network adapter (micro-dropouts in game)
    @{ Name = "Device Power Management Off (USB / HID / Network)"; Script = {
        param($tempDir)
        try {
            if (Test-Laptop) { P 100 "Laptop"; L SKIP "Laptop detected - device power saving left enabled (battery life)"; return }
            P 0 "Reading devices"
            $devs = @(Get-CimInstance -Namespace 'root\wmi' -ClassName MSPower_DeviceEnable -ErrorAction Stop)
            $changed = 0; $i = 0
            foreach ($d in $devs) {
                $i++
                if ($d.Enable) {
                    try { Set-CimInstance -InputObject $d -Property @{ Enable = $false } -ErrorAction Stop; $changed++; Add-Changed } catch { }
                } else { Add-Same }
                if ($i % 5 -eq 0) { P ([int](95 * $i / [Math]::Max(1, $devs.Count))) "Device $i/$($devs.Count)" }
            }
            P 100 "Done"
            L SUCCESS "'Allow the computer to turn off this device' disabled on $changed of $($devs.Count) device(s)"
        } catch { L ERROR "Device power management failed: $($_.Exception.Message)" }
    } },

    # Unused devices: "ghost" Device Manager entries + old unused driver versions
    @{ Name = "Device Cleanup (ghost devices + old driver packages)"; Timeout = 600; Script = {
        param($tempDir)
        try {
            # ---- 1) Ghost devices: installed once, no longer plugged in ----
            P 0 "Listing devices"
            $present = @{}
            foreach ($d in @(Get-PnpDevice -PresentOnly -ErrorAction Stop)) { $present[[string]$d.InstanceId] = $true }
            $allDevs = @(Get-PnpDevice -ErrorAction Stop)
            # Device classes covered (USB, controllers/mice/keyboards, Bluetooth, old PCI cards, old monitors, old audio devices...)
            $prefixes    = @('USB\', 'USBSTOR\', 'HID\', 'BTHENUM\', 'BTH\', 'PCI\', 'SCSI\', 'DISPLAY\', 'WPDBUSENUM\', 'SWD\MMDEVAPI\', 'USBPRINT\', 'IMAGE\')
            $keepClasses = @('Volume', 'VolumeSnapshot', 'Computer', 'Processor', 'System', 'SecurityDevices', 'Firmware')
            $ghosts = New-Object 'System.Collections.Generic.List[object]'
            foreach ($d in $allDevs) {
                $id = [string]$d.InstanceId
                if ($present.ContainsKey($id) -or ($keepClasses -contains $d.Class)) { continue }
                foreach ($px in $prefixes) { if ($id.StartsWith($px, [StringComparison]::OrdinalIgnoreCase)) { $ghosts.Add($d); break } }
            }
            L INFO "Disconnected (ghost) devices found: $($ghosts.Count) (out of $($allDevs.Count) known devices)"

            $removed = 0; $failed = 0
            if ($ghosts.Count -gt 0) {
                # List kept: a removed device reinstalls itself next time it is plugged in
                $csvDir = Join-Path ([Environment]::GetFolderPath('MyDocuments')) 'CleanWindows'
                if (-not (Test-Path -LiteralPath $csvDir)) { New-Item -ItemType Directory -Path $csvDir -Force | Out-Null }
                $csv = Join-Path $csvDir 'CleanWindows-RemovedGhostDevices.csv'
                try { $ghosts | Select-Object Class, FriendlyName, InstanceId | Export-Csv -LiteralPath $csv -NoTypeInformation -Encoding UTF8; L INFO "Removed-device list saved: $csv" } catch { }
                $i = 0
                foreach ($d in $ghosts) {
                    $i++
                    $r = Invoke-Native pnputil.exe @('/remove-device', [string]$d.InstanceId)
                    if ($r.Code -in 0, 3010) { $removed++; if ($removed -le 40) { L INFO "Ghost device removed: [$($d.Class)] $($d.FriendlyName)" } } else { $failed++ }
                    P (3 + [int](42 * $i / $ghosts.Count)) "Ghost device $i/$($ghosts.Count)"
                }
            }

            # ---- 2) Old third-party driver versions (e.g. old graphics drivers): keep the newest ----
            P 50 "Reading third-party driver packages (can take a minute)"
            $drivers = @(Get-WindowsDriver -Online -All -ErrorAction Stop)
            $groups = $drivers | Group-Object -Property { '{0}|{1}|{2}' -f (Split-Path ([string]$_.OriginalFileName) -Leaf), $_.ProviderName, $_.ClassName }
            $targets = New-Object 'System.Collections.Generic.List[object]'
            foreach ($g in $groups) {
                if ($g.Count -lt 2) { continue }
                $sorted = @($g.Group | Sort-Object -Property Date, Version -Descending)
                foreach ($o in ($sorted | Select-Object -Skip 1)) { if (-not $o.BootCritical) { $targets.Add($o) } }
            }
            L INFO "Old third-party driver packages found: $($targets.Count) (of $($drivers.Count) packages)"
            $oldRemoved = 0; $oldInUse = 0; $j = 0
            foreach ($o in $targets) {
                $j++
                # Without /force: Windows refuses to delete a driver still used by a device
                $r = Invoke-Native pnputil.exe @('/delete-driver', [string]$o.Driver)
                if ($r.Code -in 0, 3010) { $oldRemoved++; L INFO "Old driver removed: $($o.Driver) [$($o.ProviderName) / $($o.ClassName) $($o.Version)]" } else { $oldInUse++ }
                P (52 + [int](46 * $j / [Math]::Max(1, $targets.Count))) "Old driver $j/$($targets.Count)"
            }
            P 100 "Done"
            L SUCCESS "Device cleanup: $removed ghost device(s) removed ($failed not removable), $oldRemoved old driver package(s) removed ($oldInUse kept: still in use)"
        } catch { L ERROR "Device cleanup failed: $($_.Exception.Message)" }
    } },

    # Windows component store: removes old component versions (often frees several GB; can take several minutes)
    @{ Name = "Component Store Cleanup (DISM)"; Timeout = 900; Script = {
        param($tempDir, $selfPath, $cleanDownloads, $runCleanup)
        try {
            if (-not $runCleanup) { P 100 "Disabled"; L SKIP "Component store cleanup disabled (RunComponentCleanup = false)"; return }
            P 0 "Running DISM StartComponentCleanup"
            Invoke-Proc 'dism.exe' '/Online /Cleanup-Image /StartComponentCleanup /NoRestart' '' 3 95 'Cleaning the component store' 150
            $code = $global:LastExitCode2
            P 100 "Done"
            $hex = '0x{0:X8}' -f [int32]$code
            if ($code -in 0, 3010) { L SUCCESS "Component store cleaned (DISM exit code $code)" }
            elseif ($hex -eq '0x800F0806') {
                # CBS_E_PENDING: Windows has updates / component changes waiting for a reboot - not an error
                L INFO "Component store cleanup postponed: Windows has changes pending a reboot ($hex). Reboot, then run the script again to clean it"
            }
            else { L WARNING "DISM finished with exit code $code ($hex)" }
        } catch { L ERROR "Component store cleanup failed: $($_.Exception.Message)" }
    } },

    # Hardware check: RAM (XMP / EXPO), PCIe link and Resizable BAR of the NVIDIA card, DirectStorage (BypassIO)
    @{ Name = "Hardware Health Check (RAM speed, PCIe, Resizable BAR, DirectStorage)"; Script = {
        param($tempDir)
        function Note { param([string]$Text) L INFO ("CHECK " + $Text) }
        try {
            $cs = Get-CimInstance Win32_ComputerSystem -ErrorAction SilentlyContinue
            if ($cs -and $cs.Model -match 'Virtual|VMware|KVM|HVM') { Note "Virtual machine detected ($($cs.Model)): hardware checks may not be meaningful" }

            P 5 "Memory"
            try {
                $mem = @(Get-CimInstance Win32_PhysicalMemory -ErrorAction Stop)
                if ($mem.Count -gt 0) {
                    $type = switch ([int]$mem[0].SMBIOSMemoryType) { 34 { 'DDR5' } 26 { 'DDR4' } 24 { 'DDR3' } default { 'unknown type' } }
                    $cfg  = [int](($mem | Measure-Object -Property ConfiguredClockSpeed -Maximum).Maximum)
                    $gb   = [math]::Round((($mem | Measure-Object -Property Capacity -Sum).Sum) / 1GB)
                    Note "RAM: $gb GB in $($mem.Count) module(s), $type at $cfg MT/s"
                    if (($type -eq 'DDR5' -and $cfg -le 4800) -or ($type -eq 'DDR4' -and $cfg -le 2666)) { Note "HINT RAM: it runs at the standard JEDEC speed - if your kit is rated faster, enable XMP / EXPO in the BIOS" }
                    if ($mem.Count -eq 1) { Note "HINT RAM: a single module = single channel; two identical modules double the memory bandwidth" }
                }
            } catch { Note "RAM: unavailable" }

            P 30 "NVIDIA GPU link"
            try {
                $smi = $null
                foreach ($c in "$env:SystemRoot\System32\nvidia-smi.exe", "$env:ProgramFiles\NVIDIA Corporation\NVSMI\nvidia-smi.exe") { if (Test-Path -LiteralPath $c) { $smi = $c; break } }
                if (-not $smi) { $cmd = Get-Command nvidia-smi.exe -ErrorAction SilentlyContinue; if ($cmd) { $smi = $cmd.Source } }
                if ($smi) {
                    $q = Invoke-Native $smi @('--query-gpu=name,driver_version,pcie.link.gen.current,pcie.link.gen.max,pcie.link.width.current,pcie.link.width.max', '--format=csv,noheader')
                    if ($q.Code -eq 0 -and $q.Out.Trim()) {
                        $f = @($q.Out.Trim().Split("`n")[0].Split(',') | ForEach-Object { $_.Trim() })
                        Note "GPU: $($f[0]) | driver $($f[1]) | PCIe gen $($f[2]) (max $($f[3])), x$($f[4]) (max x$($f[5]))"
                        if ([int]$f[5] -lt 16) { Note "HINT GPU: the card negotiates only x$($f[5]) - check it sits in the main x16 slot" }
                        elseif ([int]$f[4] -lt [int]$f[5]) { Note "HINT GPU: the link is currently x$($f[4]) instead of x$($f[5]) (can be normal at idle - re-check under load)" }
                    }
                    $m  = Invoke-Native $smi @('-q', '-d', 'MEMORY')
                    $bm = [regex]::Match($m.Out, '(?s)BAR1 Memory Usage\s+Total\s*:\s*(\d+)\s*MiB')
                    if ($bm.Success) {
                        $bar = [int]$bm.Groups[1].Value
                        if ($bar -ge 8192) { Note "Resizable BAR: ON (BAR1 = $bar MiB)" }
                        else { Note "Resizable BAR: OFF (BAR1 = $bar MiB) - HINT: enable 'Above 4G Decoding' and 'Re-Size BAR' in the BIOS" }
                    }
                } else { Note "NVIDIA tools (nvidia-smi) not found: PCIe / Resizable BAR checks skipped" }
            } catch { Note "GPU link: unavailable" }

            P 70 "DirectStorage / BypassIO"
            try {
                $by  = Invoke-Native fsutil.exe @('bypassIo', 'state', "$env:SystemDrive\")
                $txt = (($by.Out -split "`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ } | Select-Object -First 3) -join ' / ')
                Note "BypassIO (DirectStorage) on ${env:SystemDrive}: $txt"
            } catch { Note "BypassIO: unavailable" }

            P 100 "Done"
            L SUCCESS "Hardware check completed (see the CHECK / HINT lines in the summary file)"
        } catch { L ERROR "Hardware check failed: $($_.Exception.Message)" }
    } },

    # Final check: reads back the PC's actual state (shown in CLEANWINDOWS-SUMMARY.TXT)
    @{ Name = "Final Check (read-back report)"; Script = {
        param($tempDir)
        function Chk { param($Label, [scriptblock]$Get) try { $v = & $Get; L INFO ("CHECK {0}: {1}" -f $Label, $v) } catch { L INFO ("CHECK {0}: unavailable" -f $Label) } }
        try {
            P 5 "Reading system state"
            Chk 'Active power plan' { ((Invoke-Native powercfg.exe @('/getactivescheme')).Out.Trim() -replace '\s+', ' ') }
            Chk 'Game Mode' { (Get-ItemProperty -LiteralPath 'HKCU:\Software\Microsoft\GameBar' -ErrorAction Stop).AutoGameModeEnabled }
            Chk 'GPU scheduling (HwSchMode, 2 = on)' { (Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control\GraphicsDrivers' -ErrorAction Stop).HwSchMode }
            Chk 'Theme apps / system (0 = dark)' { $k = Get-ItemProperty -LiteralPath 'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Themes\Personalize' -ErrorAction Stop; "$($k.AppsUseLightTheme) / $($k.SystemUsesLightTheme)" }
            Chk 'Window animations (MinAnimate, 0 = off)' { (Get-ItemProperty -LiteralPath 'HKCU:\Control Panel\Desktop\WindowMetrics' -ErrorAction Stop).MinAnimate }
            Chk 'Mouse acceleration (MouseSpeed / Threshold1 / Threshold2, 0 = off) + sensitivity' { $m = Get-ItemProperty -LiteralPath 'HKCU:\Control Panel\Mouse' -ErrorAction Stop; "$($m.MouseSpeed) / $($m.MouseThreshold1) / $($m.MouseThreshold2) + $($m.MouseSensitivity)" }
            P 30 "Security / virtualization"
            Chk 'Defender real-time protection' { (Get-MpComputerStatus -ErrorAction Stop).RealTimeProtectionEnabled }
            Chk 'Virtualization-based security (0 off, 1 configured, 2 running)' { (Get-CimInstance -Namespace 'root\Microsoft\Windows\DeviceGuard' -ClassName Win32_DeviceGuard -ErrorAction Stop).VirtualizationBasedSecurityStatus }
            Chk 'Hypervisor launch type' { $o = (Invoke-Native bcdedit.exe @('/enum', '{current}')).Out -split "`n" | Where-Object { $_ -match 'hypervisorlaunchtype' } | Select-Object -First 1; if ($o) { $o.Trim() -replace '\s+', ' ' } else { 'not set' } }
            P 55 "Processes / services"
            Chk 'Running processes (svchost)' { "$(@(Get-Process).Count) ($(@(Get-Process -Name svchost -ErrorAction SilentlyContinue).Count))" }
            Chk 'Services running / automatic' { "$(@(Get-Service | Where-Object { $_.Status -eq 'Running' }).Count) / $(@(Get-Service | Where-Object { $_.StartType -eq 'Automatic' }).Count)" }
            P 75 "Network / display / disk"
            Chk 'Active network bindings' { foreach ($a in @(Get-NetAdapter -Physical -ErrorAction Stop | Where-Object { $_.Status -eq 'Up' })) { "$($a.Name): " + ((Get-NetAdapterBinding -Name $a.Name | Where-Object { $_.Enabled } | ForEach-Object { $_.ComponentID }) -join ', ') } }
            Chk 'Display mode' { (Get-CimInstance Win32_VideoController -ErrorAction Stop | ForEach-Object { "$($_.Name) $($_.CurrentHorizontalResolution)x$($_.CurrentVerticalResolution) @ $($_.CurrentRefreshRate) Hz" }) -join ' | ' }
            Chk 'Free space on C:' { "{0:N1} GB" -f ((Get-PSDrive -Name C -ErrorAction Stop).Free / 1GB) }
            P 100 "Done"
            L SUCCESS "Final check completed (see 'VERIFICATION DE L ETAT FINAL' in the summary file)"
        } catch { L ERROR "Final check failed: $($_.Exception.Message)" }
    } },

    # Explorer restart (applies context menu, theme, Start menu)
    @{ Name = "Restart Explorer (apply changes)"; Script = {
        param($tempDir)
        try {
            P 0 "Restarting Explorer"
            Stop-Process -Name 'explorer' -Force -ErrorAction SilentlyContinue
            Start-Sleep -Seconds 3
            P 60 "Waiting for the shell"
            if (-not (Get-Process -Name 'explorer' -ErrorAction SilentlyContinue)) { Start-Process 'explorer.exe' }
            Start-Sleep -Seconds 2
            P 100 "Done"
            L SUCCESS "Explorer restarted"
        } catch { L ERROR "Explorer restart failed: $($_.Exception.Message)" }
    } },

    # Final cleanup: Downloads + C: drive
    @{ Name = "Final Cleanup (Downloads / Disk C:)"; Script = {
        param($tempDir, $selfPath, $cleanDownloads)
        try {
            function Clear-Folder {
                param($Path)
                if (-not (Test-Path -LiteralPath $Path)) { return }
                Get-ChildItem -LiteralPath $Path -Force -ErrorAction SilentlyContinue | Remove-Item -Recurse -Force -ErrorAction SilentlyContinue
            }
            $free0 = (Get-PSDrive -Name C).Free

            P 0 "User temp files"
            Clear-Folder $env:TEMP
            P 10 "Windows temp files"
            Clear-Folder "$env:SystemRoot\Temp"

            P 20 "Windows Update download cache"
            $wu = Get-Service -Name 'wuauserv' -ErrorAction SilentlyContinue
            $wasRunning = ($wu -and $wu.Status -eq 'Running')
            Stop-Service -Name 'wuauserv' -Force -ErrorAction SilentlyContinue
            Clear-Folder "$env:SystemRoot\SoftwareDistribution\Download"
            if ($wasRunning) { Start-Service -Name 'wuauserv' -ErrorAction SilentlyContinue }

            P 35 "Delivery Optimization cache"
            try { Delete-DeliveryOptimizationCache -Force -ErrorAction Stop } catch { }

            P 45 "Crash dumps / error reports / thumbnails"
            Clear-Folder "$env:ProgramData\Microsoft\Windows\WER\ReportQueue"
            Clear-Folder "$env:ProgramData\Microsoft\Windows\WER\ReportArchive"
            Clear-Folder "$env:SystemRoot\Minidump"
            Clear-Folder "$env:LOCALAPPDATA\CrashDumps"
            Remove-Item -LiteralPath "$env:SystemRoot\MEMORY.DMP" -Force -ErrorAction SilentlyContinue
            Get-ChildItem -Path "$env:LOCALAPPDATA\Microsoft\Windows\Explorer" -Filter 'thumbcache_*.db' -Force -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue

            P 60 "Recycle Bin"
            Clear-RecycleBin -Force -ErrorAction SilentlyContinue

            P 70 "Downloads folder"
            if ($cleanDownloads) {
                $dl = $null
                try { $dl = [Environment]::ExpandEnvironmentVariables((Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\User Shell Folders' -ErrorAction Stop).'{374DE290-123F-4565-9164-6711B66C4B6D}') } catch { }
                if (-not $dl) { $dl = Join-Path $env:USERPROFILE 'Downloads' }
                $n = 0
                $scriptDir = $null
                if ($selfPath) { try { $scriptDir = (Split-Path -Parent $selfPath).TrimEnd('\') } catch { } }
                Add-Type -AssemblyName Microsoft.VisualBasic
                $fs = [Microsoft.VisualBasic.FileIO.FileSystem]
                $ui = [Microsoft.VisualBasic.FileIO.UIOption]::OnlyErrorDialogs
                $bin = [Microsoft.VisualBasic.FileIO.RecycleOption]::SendToRecycleBin
                if (Test-Path -LiteralPath $dl) {
                    foreach ($item in @(Get-ChildItem -LiteralPath $dl -Force -ErrorAction SilentlyContinue)) {
                        # Never delete the script, its launchers or the folder the script runs from
                        if ($item.FullName -eq $selfPath -or $item.Name -like 'AllInOne*' -or $item.Name -like 'Launch-*.bat' -or $item.Name -like '*CleanWindows*') { continue }
                        if ($scriptDir -and ($scriptDir -eq $item.FullName.TrimEnd('\') -or $scriptDir.StartsWith($item.FullName.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase))) { continue }
                        # Sent to the Recycle Bin (emptied above, before this step), so everything stays recoverable
                        try {
                            if ($item.PSIsContainer) { $fs::DeleteDirectory($item.FullName, $ui, $bin) } else { $fs::DeleteFile($item.FullName, $ui, $bin) }
                            $n++
                        } catch { L INFO "Could not move to Recycle Bin: $($item.Name)" }
                    }
                    L INFO "Downloads cleaned: $n item(s) moved to the Recycle Bin from $dl"
                }
            } else { L INFO "Downloads folder cleanup disabled (CleanUserDownloads = false)" }

            P 95 "Computing freed space"
            $freed = [math]::Round(((Get-PSDrive -Name C).Free - $free0) / 1MB)
            P 100 "Done"
            L SUCCESS "Final cleanup completed - about $freed MB freed on C:"
        } catch { L ERROR "Final cleanup failed: $($_.Exception.Message)" }
    } }

    # Edge / WebView2 : optimized (not removed) by the task "Edge / WebView2 - Gaming Optimization".
)

# =============================================================================
# MAIN EXECUTION
# =============================================================================
# Task selection: -Only / -Skip (words contained in the name, comma-separated) and -List
$onlyList = @($Only -split '[,;]' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
$skipList = @($Skip -split '[,;]' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
$selected = @($Tasks)
if ($onlyList.Count -gt 0) { $selected = @($selected | Where-Object { $n = $_.Name; @($onlyList | Where-Object { $n -like "*$_*" }).Count -gt 0 }) }
if ($skipList.Count -gt 0) { $selected = @($selected | Where-Object { $n = $_.Name; @($skipList | Where-Object { $n -like "*$_*" }).Count -eq 0 }) }
if ($List) {
    Write-Host ""
    $k = 0
    foreach ($t in $Tasks) { $k++; $mark = if ($selected -contains $t) { '*' } else { ' ' }; Write-Host ("{0} {1,2}. {2}" -f $mark, $k, $t.Name) }
    Write-Host ""
    Write-Host "(* = task that would run with the current -Only / -Skip)" -ForegroundColor Gray
    Read-Host "Press Enter to close"
    Exit
}
if ($selected.Count -eq 0) {
    Write-Host "No task matches -Only / -Skip. Run with -List to see the task names." -ForegroundColor Yellow
    Read-Host "Press Enter to close"
    Exit
}
# Game launchers: asked at startup (unless -Launchers Yes / No was given)
$launcherRx = '^Install (Steam|Escape From Tarkov Launcher)$'
$launcherTasks = @($selected | Where-Object { $_.Name -match $launcherRx })
if ($launcherTasks.Count -gt 0) {
    $wantLaunchers = $Launchers
    if ($wantLaunchers -eq 'Ask') {
        Write-Host ""
        Write-Host "Do you want to install the game launchers?" -ForegroundColor Cyan
        foreach ($lt in $launcherTasks) { Write-Host ("  - " + ($lt.Name -replace '^Install ', '')) -ForegroundColor Gray }
        Write-Host "(launchers that are already installed are skipped anyway)" -ForegroundColor DarkGray
        do {
            $ans = ([string](Read-Host "Install game launchers? [Y/N]")).Trim().ToUpperInvariant()
        } while ($ans -notin @('Y', 'YES', 'N', 'NO', 'O', 'OUI'))
        $wantLaunchers = if ($ans -in @('Y', 'YES', 'O', 'OUI')) { 'Yes' } else { 'No' }
    }
    if ($wantLaunchers -eq 'No') {
        $selected = @($selected | Where-Object { $_.Name -notmatch $launcherRx })
        Write-Host "Game launchers will NOT be installed." -ForegroundColor Yellow
    } else {
        Write-Host "Game launchers will be installed." -ForegroundColor Green
    }
    Write-Log "Game launchers: $wantLaunchers"
    if ($selected.Count -eq 0) { Write-Host "No task left to run." -ForegroundColor Yellow; Read-Host "Press Enter to close"; Exit }
}

# NVIDIA Profile Inspector tweaks: asked at startup (unless -NvidiaProfile Yes / No was given), only if an NVIDIA GPU is present
$nvProfileRx = '^NVIDIA - Profile Inspector Gaming Settings$'
$nvProfileTasks = @($selected | Where-Object { $_.Name -match $nvProfileRx })
if ($nvProfileTasks.Count -gt 0) {
    $hasNvidia = @(Get-CimInstance Win32_VideoController -ErrorAction SilentlyContinue | Where-Object { $_.Name -match 'NVIDIA' -or $_.PNPDeviceID -match 'VEN_10DE' }).Count -gt 0
    $wantNvProfile = $NvidiaProfile
    if (-not $hasNvidia) {
        $wantNvProfile = 'No'
        Write-Log "NVIDIA Profile Inspector: no NVIDIA GPU detected - task removed"
    } elseif ($wantNvProfile -eq 'Ask') {
        Write-Host ""
        Write-Host "NVIDIA Profile Inspector (global driver profile):" -ForegroundColor Cyan
        Write-Host "  - Power management mode: Prefer maximum performance, Threaded optimization: On" -ForegroundColor Gray
        Write-Host "  - Texture filtering: High performance, V-Sync: Force off, G-Sync: Off, Low Latency Mode: Off" -ForegroundColor Gray
        Write-Host "  - Resizable BAR: enabled in the driver profile (BIOS Above 4G Decoding + Re-Size BAR still required, CSM off)" -ForegroundColor Gray
        Write-Host "  - AA / FXAA / MFAA / AO / frame limiters / triple buffering: Off (application-controlled)" -ForegroundColor Gray
        Write-Host "  - Shader Cache size: Unlimited, Preferred refresh rate: Highest available" -ForegroundColor Gray
        do {
            $ans = ([string](Read-Host "Apply NVIDIA gaming profile (max performance, V-Sync off, G-Sync off, ReBAR, unlimited shader cache)? [Y/N]")).Trim().ToUpperInvariant()
        } while ($ans -notin @('Y', 'YES', 'N', 'NO', 'O', 'OUI'))
        $wantNvProfile = if ($ans -in @('Y', 'YES', 'O', 'OUI')) { 'Yes' } else { 'No' }
    }
    if ($wantNvProfile -eq 'No') {
        $selected = @($selected | Where-Object { $_.Name -notmatch $nvProfileRx })
        if ($hasNvidia) { Write-Host "NVIDIA Profile Inspector optimizations will NOT be applied." -ForegroundColor Yellow }
    } else {
        Write-Host "NVIDIA Profile Inspector optimizations will be applied." -ForegroundColor Green
    }
    Write-Log "NVIDIA Profile Inspector: $wantNvProfile"
    if ($selected.Count -eq 0) { Write-Host "No task left to run." -ForegroundColor Yellow; Read-Host "Press Enter to close"; Exit }
}

if ($selected.Count -ne $Tasks.Count) { Write-Log "Task selection: $($selected.Count) of $($Tasks.Count) (Only='$Only' Skip='$Skip')" }


Write-Host ""
Write-Host "All-In-One Clean Windows - $($selected.Count) tasks (timeout ${TaskTimeoutSeconds}s each, silent mode)" -ForegroundColor Cyan
Write-Host "Log: $script:ActiveLog" -ForegroundColor Gray
Write-Host ""

try { [Console]::CursorVisible = $false } catch { }
$i = 0
foreach ($t in $selected) {
    $i++
    Invoke-Task -Name $t.Name -Script $t.Script -Index $i -Total $selected.Count -Timeout $t.Timeout
}

try { [Console]::CursorVisible = $true } catch { }
try { $Host.UI.RawUI.WindowTitle = "CleanWindows - finished" } catch { }
Write-Log "=== All-In-One Clean Windows finished ===" "SUCCESS"

$bad = @($script:Summary | Where-Object { $_.Status -like 'TIMEOUT*' -or $_.Status -like 'ERROR*' })
Write-Host ""
if ($bad.Count -eq 0) {
    Write-Host "Done! All tasks completed." -ForegroundColor Green
} else {
    Write-Host "Done with $($bad.Count) problem(s):" -ForegroundColor Yellow
    $bad | ForEach-Object { Write-Host "  - $($_.Name): $($_.Status)" -ForegroundColor Yellow }
}
# Ready-to-send summary (tasks, durations, warnings / errors)
$resumePath = $null
try {
    $resumePath = Join-Path $docs 'CLEANWINDOWS-SUMMARY.TXT'
    $out = New-Object 'System.Collections.Generic.List[string]'
    $out.Add("All-In-One Clean Windows - summary - $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')")
    $out.Add("Total duration: $([int]((Get-Date) - $script:RunStart).TotalMinutes) min | Full log: $script:ActiveLog")
    $out.Add('')
    $out.Add('TASKS')
    foreach ($s in $script:Summary) { $out.Add(("  {0,-62} {1,-20} {2,5}s   changed: {3,-4} already set: {4}" -f $s.Name, $s.Status, $s.Seconds, $s.Changed, $s.Same)) }
    $out.Add('')
    $out.Add('FINAL STATE CHECK')
    foreach ($ck in $script:Checks) { $out.Add("  $ck") }
    $out.Add('')
    # Before -> now measurements (the full effect on services / processes only shows after a reboot)
    try {
        $after = Get-SystemMetrics
        $ref   = $script:BaselineRef
        $out.Add('MEASUREMENTS (before -> now; full effect shows after reboot)')
        foreach ($mk in $after.Keys) { $out.Add(("  {0,-18} {1,8} -> {2,8}" -f $mk, $(if ($ref) { $ref.$mk } else { 'n/a' }), $after[$mk])) }
        $out.Add('')
    } catch { }
    $out.Add("WARNINGS / ERRORS ($($script:Problems.Count))")
    foreach ($pl in $script:Problems) { $out.Add("  $pl") }
    Set-Content -LiteralPath $resumePath -Value $out -Encoding UTF8
} catch { $resumePath = $null }

# --- "After reboot" report: a small script runs ONCE at the next sign-in ---
$postTemplate = @'
Start-Sleep -Seconds 150
$ErrorActionPreference = 'SilentlyContinue'
$baseFile = '__BASE__'
$outFile  = '__OUT__'
$os  = Get-CimInstance Win32_OperatingSystem
$svc = @(Get-Service)
$now = [ordered]@{
    Processes       = @(Get-Process).Count
    Svchost         = @(Get-Process -Name svchost).Count
    ServicesRunning = @($svc | Where-Object { $_.Status -eq 'Running' }).Count
    ServicesAuto    = @($svc | Where-Object { $_.StartType -eq 'Automatic' }).Count
    RamUsedGB       = [math]::Round(($os.TotalVisibleMemorySize - $os.FreePhysicalMemory) / 1MB, 2)
    FreeDiskGB      = [math]::Round((Get-PSDrive -Name C).Free / 1GB, 1)
}
$base = $null
if (Test-Path -LiteralPath $baseFile) { $base = (Get-Content -LiteralPath $baseFile -Raw | ConvertFrom-Json).Metrics }
$o = New-Object 'System.Collections.Generic.List[string]'
$o.Add('All-In-One Clean Windows - after reboot - ' + (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'))
$o.Add('(measured about 2 min 30 s after sign-in; "before" = measurement taken before the script''s first run)')
$o.Add('')
foreach ($k in $now.Keys) { $b = if ($base) { $base.$k } else { 'n/a' }; $o.Add(('  {0,-18} {1,8} -> {2,8}' -f $k, $b, $now[$k])) }
try {
    $e  = Get-WinEvent -FilterHashtable @{ LogName = 'Microsoft-Windows-Diagnostics-Performance/Operational'; Id = 100 } -MaxEvents 1
    $x  = [xml]$e.ToXml()
    $bt = ($x.Event.EventData.Data | Where-Object { $_.Name -eq 'BootTime' }).'#text'
    if ($bt) { $o.Add(''); $o.Add(('  Boot time reported by Windows: {0:N1} s' -f ([double]$bt / 1000))) }
} catch { }
Set-Content -LiteralPath $outFile -Value $o -Encoding UTF8
'@
try {
    $postFile = Join-Path $docs 'CleanWindows-PostReboot.ps1'
    $deskDir  = [Environment]::GetFolderPath('Desktop')
    $postText = $postTemplate.Replace('__BASE__', $script:BaselineFile.Replace("'", "''")).Replace('__OUT__', (Join-Path $deskDir 'CLEANWINDOWS-AFTER-REBOOT.TXT').Replace("'", "''"))
    Set-Content -LiteralPath $postFile -Value $postText -Encoding UTF8
    $ro = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\RunOnce'
    if (-not (Test-Path -LiteralPath $ro)) { New-Item -Path $ro -Force | Out-Null }
    Set-ItemProperty -LiteralPath $ro -Name 'CleanWindowsPostReboot' -Value ('powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}"' -f $postFile)
    Write-Log "Post-reboot comparison scheduled (runs once at next sign-in): Desktop\CLEANWINDOWS-AFTER-REBOOT.TXT"
} catch { Write-Log "Could not schedule the post-reboot report: $($_.Exception.Message)" "WARNING" }
Write-Host "Full log: $script:ActiveLog" -ForegroundColor Gray
if ($resumePath) { Write-Host "Summary (send me this file if something failed): $resumePath" -ForegroundColor White }
Write-Host "After the next reboot, a before/after comparison appears on your Desktop (CLEANWINDOWS-AFTER-REBOOT.TXT)." -ForegroundColor Gray
# Open File Explorer on the CleanWindows folder (log, summary, backups, restore script), summary selected
try {
    Write-Host "Opening the CleanWindows folder (logs, backups, reports): $docs" -ForegroundColor Cyan
    if ($resumePath -and (Test-Path -LiteralPath $resumePath)) { Start-Process -FilePath 'explorer.exe' -ArgumentList ('/select,"{0}"' -f $resumePath) }
    else { Start-Process -FilePath 'explorer.exe' -ArgumentList ('"{0}"' -f $docs) }
} catch { }
Write-Host ""
Read-Host "Press Enter to close"

# Cleanup
Remove-Item $tempDir -Recurse -Force -ErrorAction SilentlyContinue

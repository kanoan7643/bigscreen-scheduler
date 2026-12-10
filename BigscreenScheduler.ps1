# Bigscreen 排程播片小程式
param([switch]$InstallOnly)
# Windows 11 的新終端機會留一個 PowerShell 黑窗（不理 -WindowStyle Hidden）
# 不是透過 conhost --headless 啟動的（舊的 bat、舊捷徑、右鍵執行）：用無視窗方式重開自己，這個結束
if (-not $InstallOnly) {
    $parentId = (Get-CimInstance Win32_Process -Filter "ProcessId=$PID").ParentProcessId
    if ((Get-Process -Id $parentId -ErrorAction SilentlyContinue).Name -ne 'conhost') {
        $rest = [Environment]::CommandLine -replace '^\s*("[^"]*"|\S+)\s*', ''
        Start-Process (Join-Path $env:SystemRoot 'System32\conhost.exe') -ArgumentList ('--headless "' + (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe') + '" ' + $rest)
        exit
    }
}
Add-Type -AssemblyName System.Windows.Forms, System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

# ===== 自動尋找 Bigscreen 和 PotPlayer =====
# Bigscreen：讀 Steam 的遊戲庫清單（遊戲可能裝在不同硬碟）
function Find-Bigscreen {
    $steamRoots = @()
    foreach ($k in 'HKCU:\Software\Valve\Steam', 'HKLM:\SOFTWARE\WOW6432Node\Valve\Steam', 'HKLM:\SOFTWARE\Valve\Steam') {
        $v = Get-ItemProperty $k -ErrorAction SilentlyContinue
        if ($v.SteamPath)   { $steamRoots += ($v.SteamPath -replace '/', '\') }
        if ($v.InstallPath) { $steamRoots += $v.InstallPath }
    }
    $steamRoots += "${env:ProgramFiles(x86)}\Steam"
    $libs = @()
    foreach ($root in ($steamRoots | Select-Object -Unique)) {
        $libs += $root
        $vdf = Join-Path $root 'steamapps\libraryfolders.vdf'
        if (Test-Path -LiteralPath $vdf) {
            foreach ($m in [regex]::Matches((Get-Content -LiteralPath $vdf -Raw), '"path"\s+"([^"]+)"')) {
                $libs += ($m.Groups[1].Value -replace '\\\\', '\')
            }
        }
    }
    foreach ($lib in ($libs | Select-Object -Unique)) {
        $dir = Join-Path $lib 'steamapps\common\Bigscreen'
        if (Test-Path -LiteralPath (Join-Path $dir 'Bigscreen.exe')) { return $dir }
    }
    return $null
}

# PotPlayer：讀安裝時寫在登錄檔的位置，再試常見安裝位置
function Find-PotPlayer {
    $c = @()
    foreach ($k in 'HKCU:\Software\DAUM\PotPlayer64', 'HKLM:\SOFTWARE\DAUM\PotPlayer64',
                   'HKCU:\Software\DAUM\PotPlayer', 'HKLM:\SOFTWARE\WOW6432Node\DAUM\PotPlayer', 'HKLM:\SOFTWARE\DAUM\PotPlayer') {
        $v = Get-ItemProperty $k -ErrorAction SilentlyContinue
        if ($v.ProgramPath) { $c += $v.ProgramPath }
    }
    foreach ($exe in 'PotPlayerMini64.exe', 'PotPlayerMini.exe') {
        $ap = Get-ItemProperty "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths\$exe" -ErrorAction SilentlyContinue
        if ($ap.'(default)') { $c += $ap.'(default)'.Trim('"', ' ') }
    }
    $c += "$env:ProgramFiles\DAUM\PotPlayer\PotPlayerMini64.exe", "${env:ProgramFiles(x86)}\DAUM\PotPlayer\PotPlayerMini.exe",
          "$env:ProgramFiles\DAUM\PotPlayer\PotPlayerMini.exe"
    foreach ($p in $c) { if ($p -and (Test-Path -LiteralPath $p)) { return $p } }
    return $null
}

$BigscreenDir = Find-Bigscreen
$PotPlayer    = Find-PotPlayer

# ===== 設定 =====
$AppVersion   = '1.0.6'   # 版本號 1.0.X；發佈新版時改這裡，也要改 GitHub 上的 version.txt
$UpdateBase   = 'https://raw.githubusercontent.com/kanoan7643/bigscreen-scheduler/main'
$Prefix       = 'Bigscreen播片_'
$AppDir       = Join-Path $env:LOCALAPPDATA 'BigscreenScheduler'
$Runner       = Join-Path $AppDir 'run.ps1'
$LastDirFile  = Join-Path $AppDir 'lastdir.txt'
$StateFile    = Join-Path $AppDir 'now.json'   # 播放中的片單和進度（緊急重開用）
# 一定要用完整路徑：排程執行時找不到單獨的 powershell.exe（會出現 0x80070002）
$PsExe        = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
# Windows 11 的新終端機不理 -WindowStyle Hidden，會留一個 PowerShell 黑窗
# 所以一律透過 conhost --headless 啟動：完全不開視窗，新舊終端機都一樣
$Conhost      = Join-Path $env:SystemRoot 'System32\conhost.exe'
$HeadPrefix   = "--headless `"$PsExe`" "
function Start-HiddenPs([string]$psArgs) { Start-Process $Conhost -PassThru -ArgumentList ($HeadPrefix + $psArgs) }
function New-HiddenAction([string]$psArgs) { New-ScheduledTaskAction -Execute $Conhost -Argument ($HeadPrefix + $psArgs) }
function Get-PsArgs($action) { $action.Arguments -replace '^--headless "[^"]*"\s*', '' }   # 拿掉前綴，只留 PowerShell 參數
# ================

# 產生實際執行的腳本（排程到時間會跑這支）
New-Item -ItemType Directory -Force $AppDir | Out-Null
$runnerCode = @'
# -Video：影片路徑，多部用 | 隔開，依序播放
# -StartTime：開演時間 HH:mm 或 HH:mm:ss（空白 = Bigscreen 準備好就播）
# -Lead：提前幾分鐘開房（只給排程清單顯示用）
# -RestartBetween：換下一片前先關房倒數 -CloseSec 秒，再重啟 Bigscreen
# -Restart：一開始先關掉 Bigscreen + SteamVR 重開（緊急重開用）；-SeekSec：第一部從第幾秒開始
param([string]$Video, [int]$Wait = 20, [string]$StartTime = '', [int]$Lead = 0,
      [switch]$RestartBetween, [int]$CloseSec = 60, [switch]$Restart, [int]$SeekSec = 0)
# 舊版排程（直接跑 powershell.exe）在 Windows 11 會留黑窗：用無視窗方式重開自己，這個結束
$parentId = (Get-CimInstance Win32_Process -Filter "ProcessId=$PID").ParentProcessId
if ((Get-Process -Id $parentId -ErrorAction SilentlyContinue).Name -ne 'conhost') {
    $rest = [Environment]::CommandLine -replace '^\s*("[^"]*"|\S+)\s*', ''
    Start-Process (Join-Path $env:SystemRoot 'System32\conhost.exe') -ArgumentList ('--headless "' + (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe') + '" ' + $rest)
    exit
}
$BigscreenDir = '__BSDIR__'
$PotPlayer    = '__POT__'
$potNames     = 'PotPlayerMini64','PotPlayerMini','PotPlayer64','PotPlayer'
$vrNames      = 'vrmonitor','vrserver','vrcompositor','vrdashboard','vrwebhelper','vrstartup','vrserverhelper'
$StateFile    = Join-Path $PSScriptRoot 'now.json'
$ReopenSec    = [Math]::Max($Wait, 60)   # 重啟後至少倒數多久才播（讓觀眾有時間重新進房）
$videos       = @($Video -split '\|' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
# 布幕上方的自訂文字（在程式的「布幕文字」設定）
$OpenText = ''; $CloseText = '休息一下・房間即將重新開啟'
$PosterFile = Join-Path $PSScriptRoot 'poster.json'
if (Test-Path -LiteralPath $PosterFile) {
    try { $pj = Get-Content -LiteralPath $PosterFile -Raw -Encoding UTF8 | ConvertFrom-Json; $OpenText = [string]$pj.Open; $CloseText = [string]$pj.Close } catch {}
}
# 換片關房倒數秒數：以程式畫面上現在的設定為準（所有排程共用）
$SettingsFile = Join-Path $PSScriptRoot 'settings.json'
if (Test-Path -LiteralPath $SettingsFile) {
    try { $sj = Get-Content -LiteralPath $SettingsFile -Raw -Encoding UTF8 | ConvertFrom-Json; if ([int]$sj.CloseSec -gt 0) { $CloseSec = [int]$sj.CloseSec } } catch {}
}

# 用螢幕真正的解析度畫（Windows 有縮放 125%/150% 時，倒數字才不會糊）
Add-Type -Namespace Dpi -Name U -MemberDefinition '[DllImport("user32.dll")] public static extern bool SetProcessDPIAware();'
[void][Dpi.U]::SetProcessDPIAware()

Add-Type -AssemblyName System.Windows.Forms, System.Drawing
Add-Type @"
using System; using System.Runtime.InteropServices;
public class W {
  [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
  [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
  [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int n);
  [DllImport("user32.dll")] public static extern bool IsIconic(IntPtr h);
  [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out RECT r);
  [DllImport("user32.dll")] public static extern void keybd_event(byte k, byte s, uint f, UIntPtr e);
  [DllImport("user32.dll")] public static extern bool SetCursorPos(int x, int y);
  [DllImport("user32.dll")] public static extern bool GetCursorPos(out POINT p);
  [DllImport("user32.dll")] static extern IntPtr CreateCursor(IntPtr hInst, int x, int y, int w, int h, byte[] andMask, byte[] xorMask);
  [DllImport("user32.dll")] static extern bool SetSystemCursor(IntPtr hcur, uint id);
  [DllImport("user32.dll")] static extern bool SystemParametersInfo(uint a, uint b, IntPtr c, uint d);
  [DllImport("user32.dll")] static extern IntPtr SendMessageTimeout(IntPtr h, uint m, IntPtr w, IntPtr l, uint f, uint t, out IntPtr r);
  public struct POINT { public int X, Y; }
  public struct RECT { public int Left, Top, Right, Bottom; }
  // 把所有系統游標換成透明的
  public static void HideCursors() {
    uint[] ids = { 32512, 32513, 32514, 32515, 32516, 32642, 32643, 32644, 32645, 32646, 32648, 32649, 32650, 32651 };
    byte[] andMask = new byte[128]; byte[] xorMask = new byte[128];
    for (int i = 0; i < 128; i++) andMask[i] = 0xFF;
    foreach (uint id in ids) SetSystemCursor(CreateCursor(IntPtr.Zero, 0, 0, 32, 32, andMask, xorMask), id);
  }
  // 還原成原本的游標
  public static void RestoreCursors() { SystemParametersInfo(0x57, 0, IntPtr.Zero, 0); }
  // 問 PotPlayer：0x5002 總長(ms) 0x5004 目前位置(ms) 0x5006 狀態(-1 沒片 0 停止 1 暫停 2 播放)
  public static long Pot(IntPtr h, int cmd) {
    IntPtr r; if (SendMessageTimeout(h, 0x400, (IntPtr)cmd, IntPtr.Zero, 2, 1000, out r) == IntPtr.Zero) return -9;
    return (long)r;
  }
}
"@
# 全域快捷鍵（倒數畫面收起來時用 F9 叫回來）
Add-Type -ReferencedAssemblies System.Windows.Forms @"
using System; using System.Windows.Forms; using System.Runtime.InteropServices;
public class HotKey : IMessageFilter {
  [DllImport("user32.dll")] public static extern bool RegisterHotKey(IntPtr h, int id, uint mod, uint vk);
  [DllImport("user32.dll")] public static extern bool UnregisterHotKey(IntPtr h, int id);
  public static volatile bool Pressed = false;
  public bool PreFilterMessage(ref Message m) { if (m.Msg == 0x0312) { Pressed = true; return true; } return false; }
}
"@
[System.Windows.Forms.Application]::AddMessageFilter((New-Object HotKey))

# 滑鼠停到最右邊、上方往下 1/4（避開 PotPlayer 上方選單和下方進度條），回傳停放位置
function Set-CursorPark($bounds) {
    [void][W]::SetCursorPos($bounds.Right - 1, $bounds.Top + [int]($bounds.Height / 4))
    Start-Sleep -Milliseconds 150
    $pt = New-Object W+POINT; [void][W]::GetCursorPos([ref]$pt); $pt
}
function Test-CursorMoved($park) {
    $now = New-Object W+POINT; [void][W]::GetCursorPos([ref]$now)
    ([Math]::Abs($now.X - $park.X) + [Math]::Abs($now.Y - $park.Y)) -gt 3
}
function Test-FullScreen($h) {
    $r = New-Object W+RECT
    [void][W]::GetWindowRect($h, [ref]$r)
    $s = [System.Windows.Forms.Screen]::FromHandle($h).Bounds
    ($r.Left -le $s.Left -and $r.Top -le $s.Top -and $r.Right -ge $s.Right -and $r.Bottom -ge $s.Bottom)
}
function Send-AltTap { [W]::keybd_event(0x12, 0, 0, [UIntPtr]::Zero); [W]::keybd_event(0x12, 0, 2, [UIntPtr]::Zero) }

# 關掉 PotPlayer（先正常關閉，5 秒沒關掉才強制結束）
function Close-Pot {
    $old = @(Get-Process -Name $potNames -ErrorAction SilentlyContinue)
    $old | ForEach-Object { [void]$_.CloseMainWindow() }
    $old | ForEach-Object { if (-not $_.WaitForExit(5000)) { Stop-Process -Id $_.Id -Force -ErrorAction SilentlyContinue } }
}
# 開 Bigscreen 免頭盔（已開著就不動），回傳「可以開播」的時間
function Start-Bigscreen {
    if (Get-Process -Name Bigscreen -ErrorAction SilentlyContinue) { return (Get-Date) }
    Start-Process -FilePath (Join-Path $BigscreenDir 'Bigscreen.exe') -WorkingDirectory $BigscreenDir -ArgumentList '-logFile "./Bigscreen_Data/output_log.txt" -usertype streamer'
    (Get-Date).AddSeconds($Wait)
}
# 關掉 PotPlayer、Bigscreen、SteamVR，再重開 Bigscreen
function Restart-Bigscreen {
    Close-Pot
    Stop-Process -Name (@('Bigscreen') + $vrNames) -Force -ErrorAction SilentlyContinue
    $until = (Get-Date).AddSeconds(15)
    while ((Get-Process -Name (@('Bigscreen') + $vrNames) -ErrorAction SilentlyContinue) -and (Get-Date) -lt $until) { Start-Sleep -Milliseconds 500 }
    Start-Sleep -Seconds 3
    Start-Bigscreen
}
function Read-State {
    try { Get-Content -LiteralPath $StateFile -Raw -Encoding UTF8 -ErrorAction Stop | ConvertFrom-Json } catch { $null }
}
# 等上一場（還在倒數或播放的另一個播片程式）結束：同一時間只讓一場在跑
# 用系統的 Mutex 排隊，上一場的程式結束（或被關掉）就會自動輪到下一場
function Wait-Previous {
    $script:Slot = New-Object System.Threading.Mutex($false, 'BigscreenRunnerSlot')
    try { [void]$script:Slot.WaitOne() } catch [System.Threading.AbandonedMutexException] { }
}
# 播完：只清掉自己的紀錄（別的場次的不要動）
function Clear-State {
    $s = Read-State
    if ($s -and [int]$s.Pid -eq $PID) { Remove-Item -LiteralPath $StateFile -ErrorAction SilentlyContinue }
}
function Save-State([int]$i) {
    @{ Pid = $PID; Videos = $videos; Index = $i; RestartBetween = [bool]$RestartBetween; CloseSec = $CloseSec } |
        ConvertTo-Json | Set-Content -Path $StateFile -Encoding UTF8
}

# ===== 全螢幕倒數畫面 =====
# $mode：'countdown' 倒數到 $target 開播 $vid；'closing' 先關房倒數到 $target → 重啟 Bigscreen → 再倒數開播
# $after：重啟後的開房倒數至少倒到這個時間（排好的開演時間）
function Show-Poster([string]$mode, [datetime]$target, [string]$vid, [int]$seek, [datetime]$after = [datetime]::MinValue) {
    $scr = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
    $poster = New-Object System.Windows.Forms.Form
    $poster.AutoScaleMode = 'None'
    $poster.FormBorderStyle = 'None'; $poster.StartPosition = 'Manual'; $poster.Bounds = $scr
    $poster.BackColor = [System.Drawing.Color]::Black; $poster.TopMost = $true
    $poster.ShowInTaskbar = $false; $poster.KeyPreview = $true; $poster.Text = '倒數'
    $poster.GetType().GetProperty('DoubleBuffered', [Reflection.BindingFlags]'NonPublic,Instance').SetValue($poster, $true)

    $H = $scr.Height
    $fontName = 'Microsoft JhengHei UI'
    $fBig   = New-Object System.Drawing.Font($fontName, [float]($H / 3), [System.Drawing.FontStyle]::Bold, [System.Drawing.GraphicsUnit]::Pixel)
    $fMid   = New-Object System.Drawing.Font($fontName, [float]($H / 16), [System.Drawing.FontStyle]::Regular, [System.Drawing.GraphicsUnit]::Pixel)
    $white  = [System.Drawing.Brushes]::White
    $fHint  = New-Object System.Drawing.Font($fontName, [float]($H / 40), [System.Drawing.FontStyle]::Regular, [System.Drawing.GraphicsUnit]::Pixel)
    $hintBrush = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(90, 90, 90))
    $subBrush  = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(170, 170, 170))
    $center = New-Object System.Drawing.StringFormat
    $center.Alignment = 'Center'; $center.LineAlignment = 'Center'

    $st = @{ Phase = $mode; Target = $target; Abort = $false; Park = $null; Hidden = $false; Pot = $null
             Deadline = $null; T = $null; Collapsed = $false; N = 0 }

    function Get-LeftText {
        $left = $st.Target - (Get-Date)
        if ($left.TotalSeconds -lt 0) { $left = [TimeSpan]::Zero }
        if ($left.TotalHours -ge 1) { '{0}:{1:mm\:ss}' -f [int][Math]::Floor($left.TotalHours), $left } else { '{0:mm\:ss}' -f $left }
    }

    # 黑底，正中間一個大大的倒數（上方可以有一行自訂文字）
    $poster.Add_Paint({
        $g = $_.Graphics
        $g.TextRenderingHint = 'AntiAliasGridFit'
        $w = $poster.ClientSize.Width
        if ($st.Phase -eq 'restarting') {
            $g.DrawString('房間重新開啟中…', $fMid, $subBrush, (New-Object System.Drawing.RectangleF(0, 0, $w, $H)), $center)
            return
        }
        if ($st.Phase -ne 'countdown' -and $st.Phase -ne 'closing') { return }
        $subText = if ($st.Phase -eq 'closing') { $CloseText } else { $OpenText }
        if ($subText) {
            $g.DrawString($subText, $fMid, $subBrush, (New-Object System.Drawing.RectangleF(($w * 0.05), ($H * 0.05), ($w * 0.9), ($H * 0.2))), $center)
        }
        $g.DrawString((Get-LeftText), $fBig, $white, (New-Object System.Drawing.RectangleF(0, 0, $w, $H)), $center)
        # 最下面的小字按鍵提示
        $g.DrawString('ESC 取消播放　　　空白鍵 關閉倒數畫面　　　F9 恢復倒數畫面', $fHint, $hintBrush, (New-Object System.Drawing.RectangleF(0, ($H * 0.9), $w, ($H * 0.08))), $center)
    })

    # Esc = 取消播放；空白鍵 = 只收起倒數畫面，時間到照樣播放
    $poster.Add_KeyDown({
        if ($_.KeyCode -eq 'Escape') { $st.Abort = $true; $timer.Stop(); $poster.Close() }
        elseif ($_.KeyCode -eq 'Space' -and ($st.Phase -eq 'countdown' -or $st.Phase -eq 'closing') -and -not $st.Collapsed) {
            # 不能用 Hide()（會結束視窗），改成移到螢幕外並取消置頂
            $poster.TopMost = $false
            $vs = [System.Windows.Forms.SystemInformation]::VirtualScreen
            $poster.Location = New-Object System.Drawing.Point(($vs.Left - $poster.Width - 100), ($vs.Top - $poster.Height - 100))
            if ($st.Hidden) { [W]::RestoreCursors(); $st.Hidden = $false }
            $st.Park = $null
            $st.Collapsed = $true
            [void][HotKey]::RegisterHotKey($poster.Handle, 1, 0x4000, 0x78)   # F9（NOREPEAT）
            $restoreForm.Show()
        }
    })

    # 倒數畫面收起來時，螢幕上方中間的小按鈕
    $restoreForm = New-Object System.Windows.Forms.Form
    $restoreForm.FormBorderStyle = 'None'; $restoreForm.StartPosition = 'Manual'
    $restoreForm.TopMost = $true; $restoreForm.ShowInTaskbar = $false; $restoreForm.Owner = $poster
    $restoreForm.AutoScaleMode = 'None'
    $bw = [int]($H * 0.42); $bh = [int]($H * 0.06)
    $restoreForm.Size = New-Object System.Drawing.Size($bw, $bh)
    $restoreForm.Location = New-Object System.Drawing.Point(($scr.Left + [int](($scr.Width - $bw) / 2)), ($scr.Top + [int]($H * 0.01)))
    $restoreBtn = New-Object System.Windows.Forms.Button
    $restoreBtn.Dock = 'Fill'
    $restoreBtn.Font = New-Object System.Drawing.Font($fontName, [float]($H / 48), [System.Drawing.FontStyle]::Regular, [System.Drawing.GraphicsUnit]::Pixel)
    $restoreBtn.BackColor = [System.Drawing.Color]::FromArgb(30, 30, 30); $restoreBtn.ForeColor = [System.Drawing.Color]::White
    $restoreBtn.FlatStyle = 'Flat'
    $restoreForm.Controls.Add($restoreBtn)
    $restoreBtn.Add_Click({ Restore-Poster })

    function Bring-Poster {
        $poster.TopMost = $false; $poster.TopMost = $true
        Send-AltTap
        [void][W]::SetForegroundWindow($poster.Handle)
        $poster.Activate()
    }
    # 把倒數畫面叫回來（按鈕或 F9）
    function Restore-Poster {
        [void][HotKey]::UnregisterHotKey($poster.Handle, 1)
        $restoreForm.Hide()
        $st.Collapsed = $false
        $poster.Location = $scr.Location
        Bring-Poster
        $st.Park = Set-CursorPark $scr
        [W]::HideCursors(); $st.Hidden = $true
    }

    $poster.Add_Shown({
        # 從排程（背景）啟動時，Windows 不會自動給鍵盤焦點：先按一下 Alt 再拉到最前面
        Bring-Poster
        $st.Park = Set-CursorPark $scr
        [W]::HideCursors(); $st.Hidden = $true
    })

    $timer = New-Object System.Windows.Forms.Timer
    $timer.Interval = 250
    $timer.Add_Tick({
        $counting = ($st.Phase -eq 'countdown' -or $st.Phase -eq 'closing')
        if ([HotKey]::Pressed) {
            [HotKey]::Pressed = $false
            if ($st.Collapsed -and $counting) { Restore-Poster }
        }
        if ($st.Collapsed) {
            if ($counting) { $restoreBtn.Text = '恢復倒數畫面（剩 ' + (Get-LeftText) + '）  F9' }
            elseif ($restoreForm.Visible) { $restoreForm.Hide() }   # 開始播放就收掉按鈕
        } elseif ($counting -and ((++$st.N) % 8 -eq 0) -and [W]::GetForegroundWindow() -ne $poster.Handle) {
            Bring-Poster   # 被別的視窗（例如剛開的 Bigscreen）搶走時拉回來，按鍵才有效
        }
        # 倒數期間動了滑鼠：游標還原
        if ($st.Hidden -and $st.Park -and (Test-CursorMoved $st.Park)) { [W]::RestoreCursors(); $st.Hidden = $false }

        switch ($st.Phase) {
            'closing' {
                if ((Get-Date) -ge $st.Target) {
                    # 關房倒數結束：重啟 Bigscreen，再倒數讓觀眾重新進房
                    $st.Phase = 'restarting'; $poster.Refresh()
                    $ready = Restart-Bigscreen
                    $reopen = (Get-Date).AddSeconds($ReopenSec)
                    $st.Target = if ($ready -gt $reopen) { $ready } else { $reopen }
                    if ($after -gt $st.Target) { $st.Target = $after }
                    $st.Phase = 'countdown'
                    if (-not $st.Collapsed) { Bring-Poster }
                }
            }
            'countdown' {
                if ((Get-Date) -ge $st.Target) {
                    $st.Phase = 'starting'; $poster.Refresh()
                    Close-Pot   # 先關掉已經開著的 PotPlayer，再播影片
                    $a = '"' + $vid + '"'
                    if ($seek -gt 0) { $a += ' /seek=' + [TimeSpan]::FromSeconds($seek).ToString('hh\:mm\:ss') }
                    Start-Process -FilePath $PotPlayer -ArgumentList $a
                    $st.Deadline = (Get-Date).AddSeconds(30); $st.Phase = 'waitpot'
                }
            }
            'waitpot' {
                $p = Get-Process -Name $potNames -ErrorAction SilentlyContinue |
                     Where-Object { $_.MainWindowHandle -ne [IntPtr]::Zero } | Select-Object -First 1
                if ($p) { $st.Pot = $p; $st.T = (Get-Date).AddSeconds(2); $st.Phase = 'settle' }
                elseif ((Get-Date) -gt $st.Deadline) { $timer.Stop(); $poster.Close() }
            }
            'settle' {
                if ((Get-Date) -ge $st.T) {
                    $timer.Stop()
                    # PotPlayer 拉到最前面並全螢幕，之後才收掉大字報
                    $poster.TopMost = $false
                    $h = $st.Pot.MainWindowHandle
                    if ([W]::IsIconic($h)) { [void][W]::ShowWindow($h, 9) }
                    for ($i = 0; $i -lt 3 -and -not (Test-FullScreen $h); $i++) {
                        Send-AltTap
                        [void][W]::SetForegroundWindow($h)
                        Start-Sleep -Milliseconds 400
                        if ([W]::GetForegroundWindow() -eq $h) {
                            [System.Windows.Forms.SendKeys]::SendWait('{ENTER}')   # PotPlayer 預設 Enter = 全螢幕
                            Start-Sleep -Milliseconds 800
                        }
                    }
                    [void][W]::SetForegroundWindow($h)
                    $poster.Close()
                }
            }
        }
        $poster.Invalidate()
    })
    $timer.Start()
    [void]$poster.ShowDialog()
    [void][HotKey]::UnregisterHotKey($poster.Handle, 1)
    $restoreForm.Dispose(); $poster.Dispose()
    $st
}

# ===== 播放中：顧滑鼠、等影片播完 =====
# 回傳 'ended'（播完）或 'closed'（PotPlayer 被關掉）
function Watch-Playback($pot) {
    $h = $pot.MainWindowHandle
    # Bigscreen 免頭盔模式有游標殘影 bug：停到右邊並換成透明游標；你一動滑鼠就還原
    $park = Set-CursorPark ([System.Windows.Forms.Screen]::FromHandle($h).Bounds)
    [W]::HideCursors(); $hidden = $true
    $seen = $false; $tot0 = 0
    try {
        while ($true) {
            Start-Sleep -Milliseconds 300
            if ($hidden -and (Test-CursorMoved $park)) { [W]::RestoreCursors(); $hidden = $false }
            if (-not (Get-Process -Id $pot.Id -ErrorAction SilentlyContinue)) { return 'closed' }
            $tot = [W]::Pot($h, 0x5002); $cur = [W]::Pot($h, 0x5004); $s = [W]::Pot($h, 0x5006)
            if ($tot -eq -9) { continue }   # 一時沒回應
            if (-not $seen) {
                if ($s -eq 2 -and $tot -gt 0) { $seen = $true; $tot0 = $tot }
                continue
            }
            # 停止 / 自己跳到別的檔案 / 播到最後 1.5 秒 都算播完
            $nextFile = [Math]::Abs($tot - $tot0) -gt 10000 -and $cur -lt 10000
            if ($s -eq 0 -or $s -eq -1 -or $nextFile -or ($tot -gt 0 -and $cur -ge ($tot - 1500))) { return 'ended' }
        }
    } finally {
        if ($hidden) { [W]::RestoreCursors() }
    }
}

try {
    # 0. 背景啟動「把 SteamVR 視窗移到螢幕外」的小幫手
    Start-Process (Join-Path $env:SystemRoot 'System32\conhost.exe') -ArgumentList ('--headless "' + (Join-Path $PSHOME 'powershell.exe') + '" -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + (Join-Path $PSScriptRoot 'hide_steamvr.ps1') + '"')

    # 開演時間（先算好，等上一場時跨過午夜也不會算錯）
    $target = Get-Date
    if ($StartTime) {
        $target = (Get-Date).Date + [TimeSpan]::Parse($StartTime)
        if ($target -lt (Get-Date).AddMinutes(-1)) { $target = $target.AddDays(1) }   # 跨午夜
    }

    # 1. 上一場還在播（或倒數中）：等它結束，不切掉正在播的片（緊急重開不用等）
    if (-not $Restart) { Wait-Previous }
    Save-State 0

    # 2. 開 Bigscreen 免頭盔
    #    緊急重開：先全部關掉再開
    #    打勾開場前重啟、而且 Bigscreen 已經開著：先關房倒數 → 重啟 → 開房倒數
    $restartFirst = $false
    if ($Restart) { $bsReadyAt = Restart-Bigscreen }
    elseif ($RestartBetween -and (Get-Process -Name Bigscreen -ErrorAction SilentlyContinue)) { $restartFirst = $true; $bsReadyAt = Get-Date }
    else { $bsReadyAt = Start-Bigscreen }
    if ($target -lt $bsReadyAt) { $target = $bsReadyAt }

    # 3. 一部一部播
    for ($i = 0; $i -lt $videos.Count; $i++) {
        Save-State $i
        if ($i -eq 0) {
            if ($restartFirst) { $r = Show-Poster 'closing' ((Get-Date).AddSeconds($CloseSec)) $videos[0] $SeekSec $target }
            else               { $r = Show-Poster 'countdown' $target $videos[0] $SeekSec }
        }
        elseif ($RestartBetween) { $r = Show-Poster 'closing' ((Get-Date).AddSeconds($CloseSec)) $videos[$i] 0 }
        else                   { $r = Show-Poster 'countdown' ((Get-Date).AddSeconds(3)) $videos[$i] 0 }   # 換片時短暫蓋住桌面
        if ($r.Abort -or -not $r.Pot) { break }
        if ((Watch-Playback $r.Pot) -eq 'closed') { break }
    }
    Clear-State
} finally {
    [W]::RestoreCursors()
}
'@
if ($BigscreenDir -and $PotPlayer) {   # 兩個都找到才更新（找不到時保留原本能用的版本）
    $runnerCode = $runnerCode.Replace('__BSDIR__', $BigscreenDir).Replace('__POT__', $PotPlayer)
    Set-Content -Path $Runner -Value $runnerCode -Encoding UTF8
}

# SteamVR 視窗隱藏小幫手：每 2 秒把 SteamVR（vrmonitor）的視窗移到螢幕外，不關閉
# Bigscreen 開著就一直顧著；Bigscreen 關掉超過 3 分鐘就自己結束（重啟中的短暫關閉不算）
$hiderCode = @'
$mutex = New-Object System.Threading.Mutex($false, 'BigscreenHideSteamVR')
if (-not $mutex.WaitOne(0)) { return }   # 已經有一個在跑了
Add-Type -AssemblyName System.Windows.Forms
Add-Type @"
using System; using System.Runtime.InteropServices;
public class HideVR {
  delegate bool P(IntPtr h, IntPtr l);
  [DllImport("user32.dll")] static extern bool EnumWindows(P f, IntPtr l);
  [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
  [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr h);
  [DllImport("user32.dll")] static extern bool GetWindowRect(IntPtr h, out R r);
  [DllImport("user32.dll")] static extern bool SetWindowPos(IntPtr h, IntPtr a, int x, int y, int cx, int cy, uint f);
  struct R { public int L, T, Rt, B; }
  public static int Hide(uint[] pids, int x, int y) {
    int n = 0;
    EnumWindows((h, l) => {
      uint p; GetWindowThreadProcessId(h, out p);
      if (Array.IndexOf(pids, p) >= 0 && IsWindowVisible(h)) {
        R r; GetWindowRect(h, out r);
        if (r.L > x + 100) { SetWindowPos(h, IntPtr.Zero, x, y, 0, 0, 0x0015); n++; }  // NOSIZE|NOZORDER|NOACTIVATE
      }
      return true; }, IntPtr.Zero);
    return n;
  }
}
"@
$vs = [System.Windows.Forms.SystemInformation]::VirtualScreen
$x = $vs.Left - 5000; $y = $vs.Top - 5000
$lastSeen = Get-Date
while ($true) {
    $pids = @(Get-Process -Name vrmonitor -ErrorAction SilentlyContinue | ForEach-Object { [uint32]$_.Id })
    if ($pids.Count -gt 0) { [void][HideVR]::Hide([uint32[]]$pids, $x, $y) }
    if (Get-Process -Name Bigscreen -ErrorAction SilentlyContinue) { $lastSeen = Get-Date }
    elseif (((Get-Date) - $lastSeen).TotalSeconds -gt 180) { break }
    Start-Sleep -Seconds 2
}
'@
Set-Content -Path (Join-Path $AppDir 'hide_steamvr.ps1') -Value $hiderCode -Encoding UTF8
if ($InstallOnly) { return }

$WaitSec = 20   # Bigscreen 剛開時至少等幾秒才播

# ===== 程式圖示（用程式畫，不用另外帶圖檔；更新時也跟著更新）=====
$IconFile = Join-Path $AppDir 'app.ico'
function New-IconBitmap([int]$s) {
    $bmp = New-Object System.Drawing.Bitmap($s, $s)
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.SmoothingMode = 'AntiAlias'
    # 圓角方塊底，紫到藍漸層
    $m = [float]($s * 0.03); $w = [float]($s - 2 * $m); $r = [float]($s * 0.22)
    $path = New-Object System.Drawing.Drawing2D.GraphicsPath
    $path.AddArc($m, $m, $r, $r, 180, 90); $path.AddArc($m + $w - $r, $m, $r, $r, 270, 90)
    $path.AddArc($m + $w - $r, $m + $w - $r, $r, $r, 0, 90); $path.AddArc($m, $m + $w - $r, $r, $r, 90, 90)
    $path.CloseFigure()
    $bg = New-Object System.Drawing.Drawing2D.LinearGradientBrush((New-Object System.Drawing.PointF(0, 0)), (New-Object System.Drawing.PointF($s, $s)),
          [System.Drawing.Color]::FromArgb(124, 77, 255), [System.Drawing.Color]::FromArgb(30, 136, 229))
    $g.FillPath($bg, $path)
    # 白色播放三角形
    $pts = [System.Drawing.PointF[]]@(
        (New-Object System.Drawing.PointF(($s * 0.33), ($s * 0.24))),
        (New-Object System.Drawing.PointF(($s * 0.33), ($s * 0.70))),
        (New-Object System.Drawing.PointF(($s * 0.70), ($s * 0.47))))
    $g.FillPolygon([System.Drawing.Brushes]::White, $pts)
    # 右下角小時鐘（太小的圖示就不畫）
    if ($s -ge 32) {
        $cx = $s * 0.72; $cy = $s * 0.72; $cr = $s * 0.21
        $g.FillEllipse([System.Drawing.Brushes]::White, [float]($cx - $cr), [float]($cy - $cr), [float](2 * $cr), [float](2 * $cr))
        $dark = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb(60, 40, 150), [float]($s * 0.045))
        $dark.StartCap = 'Round'; $dark.EndCap = 'Round'
        $g.DrawEllipse($dark, [float]($cx - $cr * 0.78), [float]($cy - $cr * 0.78), [float](1.56 * $cr), [float](1.56 * $cr))
        $g.DrawLine($dark, [float]$cx, [float]$cy, [float]$cx, [float]($cy - $cr * 0.5))
        $g.DrawLine($dark, [float]$cx, [float]$cy, [float]($cx + $cr * 0.4), [float]$cy)
    }
    $g.Dispose(); $bmp
}
# 存成 .ico（裡面放 16/24/32/48/64/256 幾種大小的 PNG）
function Save-AppIcon([string]$file) {
    $sizes = 16, 24, 32, 48, 64, 256
    $pngs = foreach ($s in $sizes) {
        $b = New-IconBitmap $s; $ms = New-Object IO.MemoryStream
        $b.Save($ms, [System.Drawing.Imaging.ImageFormat]::Png); $b.Dispose(); , $ms.ToArray()
    }
    $out = New-Object IO.MemoryStream; $bw = New-Object IO.BinaryWriter($out)
    $bw.Write([uint16]0); $bw.Write([uint16]1); $bw.Write([uint16]$sizes.Count)
    $offset = 6 + 16 * $sizes.Count
    for ($i = 0; $i -lt $sizes.Count; $i++) {
        $d = if ($sizes[$i] -ge 256) { 0 } else { $sizes[$i] }
        $bw.Write([byte]$d); $bw.Write([byte]$d); $bw.Write([byte]0); $bw.Write([byte]0)
        $bw.Write([uint16]1); $bw.Write([uint16]32); $bw.Write([uint32]$pngs[$i].Length); $bw.Write([uint32]$offset)
        $offset += $pngs[$i].Length
    }
    foreach ($p in $pngs) { $bw.Write([byte[]]$p) }
    $bw.Flush(); [IO.File]::WriteAllBytes($file, $out.ToArray())
}
try { Save-AppIcon $IconFile } catch { }

# ===== 桌面 / 開始功能表捷徑（有圖示，不用再點 bat）=====
$ShortcutName = 'Bigscreen 排程播片.lnk'
$ShortcutPaths = @(
    (Join-Path ([Environment]::GetFolderPath('Desktop')) $ShortcutName),
    (Join-Path ([Environment]::GetFolderPath('Programs')) $ShortcutName))
function Set-AppShortcut([string]$lnk) {
    $sh = New-Object -ComObject WScript.Shell
    $sc = $sh.CreateShortcut($lnk)
    $sc.TargetPath = $Conhost
    $sc.Arguments = $HeadPrefix + "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$PSCommandPath`""
    $sc.WorkingDirectory = $PSScriptRoot
    $sc.IconLocation = "$IconFile,0"
    $sc.WindowStyle = 7   # 最小化，避免閃一下黑色視窗
    $sc.Description = 'Bigscreen 排程播片'
    $sc.Save()
}
# 資料夾搬過位置：已經有的捷徑自動改成新位置
foreach ($lnk in $ShortcutPaths) {
    if (Test-Path -LiteralPath $lnk) {
        try {
            $cur = (New-Object -ComObject WScript.Shell).CreateShortcut($lnk)
            if ($cur.Arguments -notlike "*$PSCommandPath*" -or $cur.IconLocation -notlike "$IconFile*" -or $cur.TargetPath -ne $Conhost) { Set-AppShortcut $lnk }
        } catch { }
    }
}
$potNames = 'PotPlayerMini64','PotPlayerMini','PotPlayer64','PotPlayer'

Add-Type @"
using System; using System.Runtime.InteropServices;
public class PM {
  [DllImport("user32.dll")] static extern IntPtr SendMessageTimeout(IntPtr h, uint m, IntPtr w, IntPtr l, uint f, uint t, out IntPtr r);
  [DllImport("user32.dll")] static extern bool SystemParametersInfo(uint a, uint b, IntPtr c, uint d);
  public static long Pot(IntPtr h, int cmd) {
    IntPtr r; if (SendMessageTimeout(h, 0x400, (IntPtr)cmd, IntPtr.Zero, 2, 1000, out r) == IntPtr.Zero) return -9;
    return (long)r;
  }
  public static void RestoreCursors() { SystemParametersInfo(0x57, 0, IntPtr.Zero, 0); }
}
"@

function Get-RunnerArgs([string[]]$videos, [string]$startTime, [int]$lead, [bool]$restartBetween, [int]$closeSec) {
    $a = "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$Runner`" -Video `"$($videos -join '|')`" -Wait $WaitSec -StartTime `"$startTime`" -Lead $lead"
    if ($restartBetween) { $a += " -RestartBetween" }
    $a + " -CloseSec $closeSec"
}

# ===== 視窗 =====
$font = New-Object System.Drawing.Font('Microsoft JhengHei UI', 10)
$form = New-Object System.Windows.Forms.Form
$form.Text = "Bigscreen 排程播片 v$AppVersion"
$form.Size = New-Object System.Drawing.Size(640, 525)
$form.StartPosition = 'CenterScreen'
$form.Font = $font
$form.FormBorderStyle = 'FixedDialog'
$form.MaximizeBox = $false
try { $form.Icon = [System.Drawing.Icon]::FromHandle((New-IconBitmap 64).GetHicon()) } catch { }

function New-Label($text, $x, $y) {
    $l = New-Object System.Windows.Forms.Label
    $l.Text = $text; $l.Location = New-Object System.Drawing.Point($x, $y); $l.AutoSize = $true
    $form.Controls.Add($l); $l
}

# 影片（可以一次選多部，依檔名順序播放）
$script:Videos = @()
New-Label '影片：' 15 22 | Out-Null
$txtVideo = New-Object System.Windows.Forms.TextBox
$txtVideo.Location = New-Object System.Drawing.Point(80, 18)
$txtVideo.Size = New-Object System.Drawing.Size(420, 26)
$txtVideo.ReadOnly = $true
$form.Controls.Add($txtVideo)

$btnBrowse = New-Object System.Windows.Forms.Button
$btnBrowse.Text = '選擇影片'
$btnBrowse.Location = New-Object System.Drawing.Point(510, 16)
$btnBrowse.Size = New-Object System.Drawing.Size(100, 30)
$form.Controls.Add($btnBrowse)

# 日期 / 開演時間 / 重複
New-Label '日期：' 15 65 | Out-Null
$dtDate = New-Object System.Windows.Forms.DateTimePicker
$dtDate.Location = New-Object System.Drawing.Point(80, 61)
$dtDate.Size = New-Object System.Drawing.Size(160, 26)
$dtDate.Format = 'Custom'; $dtDate.CustomFormat = 'yyyy/MM/dd (ddd)'
$form.Controls.Add($dtDate)

New-Label '開演：' 260 65 | Out-Null
$dtTime = New-Object System.Windows.Forms.DateTimePicker
$dtTime.Location = New-Object System.Drawing.Point(320, 61)
$dtTime.Size = New-Object System.Drawing.Size(90, 26)
$dtTime.Format = 'Custom'; $dtTime.CustomFormat = 'HH:mm'; $dtTime.ShowUpDown = $true
$dtTime.Value = Get-Date   # 開程式時預設現在時間，方便往上調
$form.Controls.Add($dtTime)

# 小按鈕：日期和開演時間對齊電腦現在的時間
$btnNow = New-Object System.Windows.Forms.Button
$btnNow.Text = '現在'
$btnNow.Location = New-Object System.Drawing.Point(413, 60)
$btnNow.Size = New-Object System.Drawing.Size(46, 28)
$form.Controls.Add($btnNow)
(New-Object System.Windows.Forms.ToolTip).SetToolTip($btnNow, '對齊電腦時間')
$btnNow.Add_Click({ $n = Get-Date; $dtDate.Value = $n; $dtTime.Value = $n })

New-Label '重複：' 470 65 | Out-Null
$cmbRepeat = New-Object System.Windows.Forms.ComboBox
$cmbRepeat.Location = New-Object System.Drawing.Point(525, 61)
$cmbRepeat.Size = New-Object System.Drawing.Size(85, 26)
$cmbRepeat.DropDownStyle = 'DropDownList'
[void]$cmbRepeat.Items.AddRange(@('只播一次', '每天'))
$cmbRepeat.SelectedIndex = 0
$form.Controls.Add($cmbRepeat)

# 提前開房倒數
New-Label '提前' 15 108 | Out-Null
$numLead = New-Object System.Windows.Forms.NumericUpDown
$numLead.Location = New-Object System.Drawing.Point(55, 104)
$numLead.Size = New-Object System.Drawing.Size(55, 26)
$numLead.Minimum = 0; $numLead.Maximum = 120; $numLead.Value = 10
$form.Controls.Add($numLead)
New-Label '分鐘開房倒數' 115 108 | Out-Null

$btnAdd = New-Object System.Windows.Forms.Button
$btnAdd.Text = '＋ 加入排程'
$btnAdd.Location = New-Object System.Drawing.Point(380, 100)
$btnAdd.Size = New-Object System.Drawing.Size(120, 34)
$form.Controls.Add($btnAdd)

$btnTest = New-Object System.Windows.Forms.Button
$btnTest.Text = '▶ 現在測試'
$btnTest.Location = New-Object System.Drawing.Point(510, 100)
$btnTest.Size = New-Object System.Drawing.Size(100, 34)
$form.Controls.Add($btnTest)

# 換片關房倒數秒數（要不要重啟在下面排程清單打勾）
New-Label '換片關房倒數' 15 150 | Out-Null
$numClose = New-Object System.Windows.Forms.NumericUpDown
$numClose.Location = New-Object System.Drawing.Point(115, 146)
$numClose.Size = New-Object System.Drawing.Size(55, 26)
$numClose.Minimum = 10; $numClose.Maximum = 600; $numClose.Value = 60
# 秒數存在 settings.json，所有排程播放時都用這裡的設定
$SettingsFile = Join-Path $AppDir 'settings.json'
if (Test-Path -LiteralPath $SettingsFile) {
    try { $sj = Get-Content -LiteralPath $SettingsFile -Raw -Encoding UTF8 | ConvertFrom-Json
          if ([int]$sj.CloseSec -ge 10 -and [int]$sj.CloseSec -le 600) { $numClose.Value = [int]$sj.CloseSec } } catch {}
}
$numClose.Add_ValueChanged({
    @{ CloseSec = [int]$numClose.Value } | ConvertTo-Json | Set-Content -LiteralPath $SettingsFile -Encoding UTF8
    foreach ($it in $list.Items) { $it.SubItems[3].Text = Get-RestartText ([bool]$it.SubItems[3].Tag) }
    $list.Invalidate()
})
$form.Controls.Add($numClose)
New-Label '秒' 175 150 | Out-Null

# 布幕文字
$PosterFile = Join-Path $AppDir 'poster.json'
$btnPoster = New-Object System.Windows.Forms.Button
$btnPoster.Text = '布幕文字'
$btnPoster.Location = New-Object System.Drawing.Point(510, 142)
$btnPoster.Size = New-Object System.Drawing.Size(100, 34)
$form.Controls.Add($btnPoster)

# 緊急重開
$btnEmergency = New-Object System.Windows.Forms.Button
$btnEmergency.Text = '⟳ 緊急重開（接著播）'
$btnEmergency.Location = New-Object System.Drawing.Point(440, 437)
$btnEmergency.Size = New-Object System.Drawing.Size(170, 34)
$btnEmergency.BackColor = [System.Drawing.Color]::FromArgb(255, 225, 225)
$form.Controls.Add($btnEmergency)

# 排程清單
New-Label '已排程：（點「開場前重啟」那格打勾 = 這場開始前先重啟 Bigscreen）' 15 195 | Out-Null
$list = New-Object System.Windows.Forms.ListView
$list.Location = New-Object System.Drawing.Point(15, 218)
$list.Size = New-Object System.Drawing.Size(595, 210)
$list.View = 'Details'; $list.FullRowSelect = $true; $list.MultiSelect = $true
$list.OwnerDraw = $true   # 「開場前重啟」那格自己畫勾選框，其他照預設
[void]$list.Columns.Add('下次開演', 140)
[void]$list.Columns.Add('提前開房', 75)
[void]$list.Columns.Add('重複', 50)
[void]$list.Columns.Add('開場前重啟', 115)
[void]$list.Columns.Add('影片', 210)
$form.Controls.Add($list)

$btnDel = New-Object System.Windows.Forms.Button
$btnDel.Text = '刪除選取的排程'
$btnDel.Location = New-Object System.Drawing.Point(15, 438)
$btnDel.Size = New-Object System.Drawing.Size(150, 32)
$form.Controls.Add($btnDel)

# 備註
$note = New-Object System.Windows.Forms.Label
$note.Text = "※ 播放請用 Steam 小號，建議另一台電腦播放`n　（同帳號播放時，本人無法用 VR 進房）"
$note.Location = New-Object System.Drawing.Point(172, 436)
$note.AutoSize = $true
$note.ForeColor = [System.Drawing.Color]::FromArgb(120, 120, 120)
$note.Font = New-Object System.Drawing.Font('Microsoft JhengHei UI', 9)
$form.Controls.Add($note)

# ===== 功能 =====
function Get-Names($paths) { ($paths | ForEach-Object { Split-Path -Leaf $_ }) -join ' → ' }

function Get-RestartText([bool]$on) { if ($on) { "重啟 $([int]$numClose.Value) 秒" } else { '不重啟' } }

function Update-List {
    $script:Loading = $true
    $list.Items.Clear()
    $tasks = Get-ScheduledTask -TaskPath '\' -ErrorAction SilentlyContinue | Where-Object { $_.TaskName -like "$Prefix*" }
    foreach ($t in $tasks) {
        $info = $t | Get-ScheduledTaskInfo
        $daily = $t.Triggers[0].CimClass.CimClassName -eq 'MSFT_TaskDailyTrigger'
        $argText = Get-PsArgs $t.Actions[0]
        $lead = 0
        if ($argText -match '-Lead (\d+)') { $lead = [int]$Matches[1] }
        $rbOn = $argText -match '-RestartBetween'
        $cs = if ($argText -match '-CloseSec (\d+)') { [int]$Matches[1] } else { 60 }
        $next = if ($info.NextRunTime) { $info.NextRunTime.AddMinutes($lead).ToString('yyyy/MM/dd HH:mm') } else { '（已過期）' }
        $item = New-Object System.Windows.Forms.ListViewItem($next)
        [void]$item.SubItems.Add("$lead 分鐘")
        [void]$item.SubItems.Add($(if ($daily) { '每天' } else { '一次' }))
        [void]$item.SubItems.Add((Get-RestartText $rbOn))
        [void]$item.SubItems.Add((Get-Names ($t.Description -split ' \| ')))
        $item.ToolTipText = $t.Description
        $item.Tag = $t.TaskName
        $item.SubItems[3].Tag = [bool]$rbOn   # 勾選狀態存在這格
        [void]$list.Items.Add($item)
    }
    $script:Loading = $false
}

# 改某個排程要不要開場前重啟（直接改排程本身）
function Set-ItemRestart($item, [bool]$on) {
    try {
        $t = Get-ScheduledTask -TaskName $item.Tag -TaskPath '\' -ErrorAction Stop
        $a = (Get-PsArgs $t.Actions[0]) -replace ' -RestartBetween', ''
        if ($a -notmatch '-CloseSec (\d+)') { $a += ' -CloseSec 60' }
        $cs = [int]([regex]::Match($a, '-CloseSec (\d+)').Groups[1].Value)
        if ($on) { $a = $a -replace ' -CloseSec', ' -RestartBetween -CloseSec' }
        Set-ScheduledTask -TaskName $item.Tag -TaskPath '\' -Action (New-HiddenAction $a) -ErrorAction Stop | Out-Null
        $item.SubItems[3].Tag = $on
        $item.SubItems[3].Text = Get-RestartText $on
        $list.Invalidate($item.SubItems[3].Bounds)
    } catch {
        [System.Windows.Forms.MessageBox]::Show("修改排程失敗：$($_.Exception.Message)", '錯誤') | Out-Null
        Update-List
    }
}

# 畫清單：標題和其他格照預設，「開場前重啟」那格畫勾選框 + 文字
$list.Add_DrawColumnHeader({ $_.DrawDefault = $true })
$list.Add_DrawItem({ })
$list.Add_DrawSubItem({
    if ($_.ColumnIndex -ne 3) { $_.DrawDefault = $true; return }
    $g = $_.Graphics; $b = $_.Bounds
    $sel = $_.Item.Selected
    $g.FillRectangle($(if ($sel) { [System.Drawing.SystemBrushes]::Highlight } else { [System.Drawing.SystemBrushes]::Window }), $b)
    $boxState = if ($_.SubItem.Tag) { [System.Windows.Forms.VisualStyles.CheckBoxState]::CheckedNormal } else { [System.Windows.Forms.VisualStyles.CheckBoxState]::UncheckedNormal }
    $sz = [System.Windows.Forms.CheckBoxRenderer]::GetGlyphSize($g, $boxState)
    $pt = New-Object System.Drawing.Point(($b.Left + 4), ($b.Top + [int](($b.Height - $sz.Height) / 2)))
    [System.Windows.Forms.CheckBoxRenderer]::DrawCheckBox($g, $pt, $boxState)
    $tr = New-Object System.Drawing.Rectangle(($b.Left + $sz.Width + 8), $b.Top, ($b.Width - $sz.Width - 8), $b.Height)
    $fc = if ($sel) { [System.Drawing.SystemColors]::HighlightText } else { [System.Drawing.SystemColors]::WindowText }
    [System.Windows.Forms.TextRenderer]::DrawText($g, $_.SubItem.Text, $list.Font, $tr, $fc, [System.Windows.Forms.TextFormatFlags]'VerticalCenter, Left, EndEllipsis')
})
# 點「開場前重啟」那格：切換
$list.Add_MouseClick({
    $hit = $list.HitTest($_.Location)
    if ($hit.Item -and $hit.SubItem -and $hit.Item.SubItems.IndexOf($hit.SubItem) -eq 3) {
        Set-ItemRestart $hit.Item (-not [bool]$hit.SubItem.Tag)
    }
})

$btnBrowse.Add_Click({
    $dlg = New-Object System.Windows.Forms.OpenFileDialog
    $dlg.Title = '選擇要播放的影片（可按 Ctrl 多選，依檔名順序播放）'
    $dlg.Multiselect = $true
    $dlg.Filter = '影片檔|*.mp4;*.mkv;*.avi;*.mov;*.wmv;*.ts;*.m2ts;*.webm;*.flv|所有檔案|*.*'
    if (Test-Path $LastDirFile) { $dlg.InitialDirectory = (Get-Content $LastDirFile -Encoding UTF8 | Select-Object -First 1) }
    else { $dlg.InitialDirectory = [Environment]::GetFolderPath('MyVideos') }
    if ($dlg.ShowDialog() -eq 'OK') {
        $script:Videos = @($dlg.FileNames | Sort-Object)
        $txtVideo.Text = if ($script:Videos.Count -eq 1) { $script:Videos[0] } else { "$($script:Videos.Count) 部：" + (Get-Names $script:Videos) }
        Set-Content -Path $LastDirFile -Value (Split-Path $script:Videos[0]) -Encoding UTF8
    }
})

function Test-Videos {
    if ($script:Videos.Count -eq 0 -or @($script:Videos | Where-Object { -not (Test-Path -LiteralPath $_) }).Count -gt 0) {
        [System.Windows.Forms.MessageBox]::Show('請先選擇影片。', '提醒') | Out-Null; return $false
    }
    $true
}

$btnAdd.Add_Click({
    if (-not (Test-Videos)) { return }
    $start = $dtDate.Value.Date.AddHours($dtTime.Value.Hour).AddMinutes($dtTime.Value.Minute)
    $lead  = [int]$numLead.Value
    $daily = $cmbRepeat.SelectedIndex -eq 1
    if (-not $daily -and $start -le (Get-Date).AddSeconds(30)) {
        [System.Windows.Forms.MessageBox]::Show('開演時間太近或已經過了，請選未來的時間。', '提醒') | Out-Null; return
    }
    # 排程啟動時間 = 開演 - 提前分鐘；如果已經過了就 20 秒後開房（倒數會比較短）
    $at = $start.AddMinutes(-$lead)
    if (-not $daily -and $at -lt (Get-Date).AddSeconds(20)) { $at = (Get-Date).AddSeconds(20) }
    try {
        $trigger = if ($daily) { New-ScheduledTaskTrigger -Daily -At $at } else { New-ScheduledTaskTrigger -Once -At $at }
        $args2 = Get-RunnerArgs $script:Videos $start.ToString('HH:mm') $lead $false ([int]$numClose.Value)
        $action = New-HiddenAction $args2
        $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit ([TimeSpan]::Zero)
        $principal = New-ScheduledTaskPrincipal -UserId "$env:USERDOMAIN\$env:USERNAME" -LogonType Interactive
        $name = $Prefix + $start.ToString('yyyyMMdd_HHmm') + $(if ($daily) { '_每天' } else { '' })
        Register-ScheduledTask -TaskName $name -Action $action -Trigger $trigger -Settings $settings `
            -Principal $principal -Description ($script:Videos -join ' | ') -Force -ErrorAction Stop | Out-Null
        Update-List
        $when = if ($daily) { '每天 ' + $start.ToString('HH:mm') } else { $start.ToString('yyyy/MM/dd HH:mm') }
        [System.Windows.Forms.MessageBox]::Show("已排程：$when 開演（$($at.ToString('HH:mm')) 開房倒數）`n" + (Get-Names $script:Videos), '完成') | Out-Null
    } catch {
        [System.Windows.Forms.MessageBox]::Show("排程失敗：$($_.Exception.Message)", '錯誤') | Out-Null
    }
})

# 現在測試：馬上開房，倒數 20 秒後播放
$btnTest.Add_Click({
    if (-not (Test-Videos)) { return }
    $startTime = (Get-Date).AddSeconds($WaitSec).ToString('HH:mm:ss')
    Start-HiddenPs (Get-RunnerArgs $script:Videos $startTime 0 $false ([int]$numClose.Value)) | Out-Null
})

# 緊急重開：關掉 Bigscreen + SteamVR，重開後從剛剛的位置接著播
$btnEmergency.Add_Click({
    $s = $null
    if (Test-Path -LiteralPath $StateFile) { try { $s = Get-Content -LiteralPath $StateFile -Raw -Encoding UTF8 | ConvertFrom-Json } catch {} }
    $pot = Get-Process -Name $potNames -ErrorAction SilentlyContinue | Where-Object { $_.MainWindowHandle -ne [IntPtr]::Zero } | Select-Object -First 1
    $runnerAlive = $s -and (Get-Process -Id $s.Pid -ErrorAction SilentlyContinue | Where-Object { $_.Name -eq 'powershell' })

    $videos = @(); $rb = $false; $cs = [int]$numClose.Value
    if ($s -and ($runnerAlive -or ($pot -and $pot.MainWindowTitle -like ('*' + (Split-Path -Leaf @($s.Videos)[[int]$s.Index]) + '*')))) {
        $all = @($s.Videos); $videos = @($all[([int]$s.Index)..($all.Count - 1)])
        $rb = [bool]$s.RestartBetween; $cs = [int]$s.CloseSec
    } elseif ($script:Videos.Count -gt 0) {
        $videos = $script:Videos
    } else {
        [System.Windows.Forms.MessageBox]::Show('現在沒有在播的片，請先選擇影片。', '提醒') | Out-Null; return
    }

    # 讀 PotPlayer 目前播到哪（倒退 10 秒接著播）
    $seek = 0
    if ($pot -and $pot.MainWindowTitle -like ('*' + (Split-Path -Leaf $videos[0]) + '*')) {
        $ms = [PM]::Pot($pot.MainWindowHandle, 0x5004)
        if ($ms -gt 15000) { $seek = [int]($ms / 1000) - 10 }
    }
    $pos = if ($seek -gt 0) { '從 ' + [TimeSpan]::FromSeconds($seek).ToString('hh\:mm\:ss') + ' 接著播' } else { '從頭播放' }
    $ok = [System.Windows.Forms.MessageBox]::Show("會關掉 Bigscreen 和 SteamVR 再重開，然後$pos：`n$(Split-Path -Leaf $videos[0])`n`n房間裡的觀眾需要重新進房。確定重開？", '緊急重開', 'YesNo', 'Warning')
    if ($ok -ne 'Yes') { return }

    if ($runnerAlive) { Stop-Process -Id $s.Pid -Force -ErrorAction SilentlyContinue }
    [PM]::RestoreCursors()
    Start-HiddenPs ((Get-RunnerArgs $videos '' 0 $rb $cs) + " -Restart -SeekSec $seek") | Out-Null
})

# 布幕文字設定（開房倒數、關房倒數上方那行字），附小預覽
$btnPoster.Add_Click({
    $open = ''; $close = '休息一下・房間即將重新開啟'
    if (Test-Path -LiteralPath $PosterFile) {
        try { $pj = Get-Content -LiteralPath $PosterFile -Raw -Encoding UTF8 | ConvertFrom-Json; $open = [string]$pj.Open; $close = [string]$pj.Close } catch {}
    }
    $dlg = New-Object System.Windows.Forms.Form
    $dlg.Text = '布幕文字'; $dlg.Font = $font; $dlg.StartPosition = 'CenterParent'
    $dlg.FormBorderStyle = 'FixedDialog'; $dlg.MaximizeBox = $false; $dlg.MinimizeBox = $false
    $dlg.ClientSize = New-Object System.Drawing.Size(460, 470)

    $l1 = New-Object System.Windows.Forms.Label; $l1.Text = '開房倒數上方的文字（空白 = 只顯示倒數）'; $l1.AutoSize = $true
    $l1.Location = New-Object System.Drawing.Point(15, 15); $dlg.Controls.Add($l1)
    $t1 = New-Object System.Windows.Forms.TextBox; $t1.Text = $open
    $t1.Location = New-Object System.Drawing.Point(15, 40); $t1.Size = New-Object System.Drawing.Size(430, 26); $dlg.Controls.Add($t1)
    $l2 = New-Object System.Windows.Forms.Label; $l2.Text = '關房倒數上方的文字（開場前重啟時）'; $l2.AutoSize = $true
    $l2.Location = New-Object System.Drawing.Point(15, 80); $dlg.Controls.Add($l2)
    $t2 = New-Object System.Windows.Forms.TextBox; $t2.Text = $close
    $t2.Location = New-Object System.Drawing.Point(15, 105); $t2.Size = New-Object System.Drawing.Size(430, 26); $dlg.Controls.Add($t2)

    $l3 = New-Object System.Windows.Forms.Label; $l3.Text = '預覽（點文字框切換）：'; $l3.AutoSize = $true
    $l3.Location = New-Object System.Drawing.Point(15, 145); $dlg.Controls.Add($l3)
    $pv = New-Object System.Windows.Forms.Panel
    $pv.Location = New-Object System.Drawing.Point(15, 170); $pv.Size = New-Object System.Drawing.Size(430, 242)
    $pv.BackColor = [System.Drawing.Color]::Black; $dlg.Controls.Add($pv)
    $pvState = @{ Close = $false }
    $pv.Add_Paint({
        $g = $_.Graphics; $g.TextRenderingHint = 'AntiAliasGridFit'
        $w = $pv.ClientSize.Width; $h = $pv.ClientSize.Height
        $c = New-Object System.Drawing.StringFormat; $c.Alignment = 'Center'; $c.LineAlignment = 'Center'
        $fn = 'Microsoft JhengHei UI'
        $txt = if ($pvState.Close) { $t2.Text } else { $t1.Text }
        if ($txt) {
            $fm = New-Object System.Drawing.Font($fn, [float]($h / 16), [System.Drawing.FontStyle]::Regular, [System.Drawing.GraphicsUnit]::Pixel)
            $g.DrawString($txt, $fm, (New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(170, 170, 170))), (New-Object System.Drawing.RectangleF(($w * 0.05), ($h * 0.05), ($w * 0.9), ($h * 0.2))), $c)
        }
        $fb = New-Object System.Drawing.Font($fn, [float]($h / 3), [System.Drawing.FontStyle]::Bold, [System.Drawing.GraphicsUnit]::Pixel)
        $g.DrawString($(if ($pvState.Close) { '00:45' } else { '09:59' }), $fb, [System.Drawing.Brushes]::White, (New-Object System.Drawing.RectangleF(0, 0, $w, $h)), $c)
    })
    $t1.Add_TextChanged({ $pvState.Close = $false; $pv.Invalidate() }); $t1.Add_Enter({ $pvState.Close = $false; $pv.Invalidate() })
    $t2.Add_TextChanged({ $pvState.Close = $true;  $pv.Invalidate() }); $t2.Add_Enter({ $pvState.Close = $true;  $pv.Invalidate() })

    $ok = New-Object System.Windows.Forms.Button; $ok.Text = '儲存'; $ok.DialogResult = 'OK'
    $ok.Location = New-Object System.Drawing.Point(255, 425); $ok.Size = New-Object System.Drawing.Size(90, 32); $dlg.Controls.Add($ok)
    $cancel = New-Object System.Windows.Forms.Button; $cancel.Text = '取消'; $cancel.DialogResult = 'Cancel'
    $cancel.Location = New-Object System.Drawing.Point(355, 425); $cancel.Size = New-Object System.Drawing.Size(90, 32); $dlg.Controls.Add($cancel)
    $dlg.AcceptButton = $ok; $dlg.CancelButton = $cancel

    if ($dlg.ShowDialog($form) -eq 'OK') {
        @{ Open = $t1.Text.Trim(); Close = $t2.Text.Trim() } | ConvertTo-Json | Set-Content -LiteralPath $PosterFile -Encoding UTF8
    }
    $dlg.Dispose()
})

$btnDel.Add_Click({
    if ($list.SelectedItems.Count -eq 0) { return }
    $ok = [System.Windows.Forms.MessageBox]::Show("刪除 $($list.SelectedItems.Count) 個排程？", '確認', 'YesNo')
    if ($ok -ne 'Yes') { return }
    foreach ($it in @($list.SelectedItems)) { Unregister-ScheduledTask -TaskName $it.Tag -Confirm:$false -ErrorAction SilentlyContinue }
    Update-List
})

# 舊版建立的排程（直接跑 powershell.exe）改成不開視窗的方式
Get-ScheduledTask -TaskPath '\' -ErrorAction SilentlyContinue | Where-Object { $_.TaskName -like "$Prefix*" -and $_.Actions[0].Execute -ne $Conhost } | ForEach-Object {
    try { Set-ScheduledTask -TaskName $_.TaskName -TaskPath '\' -Action (New-HiddenAction (Get-PsArgs $_.Actions[0])) -ErrorAction Stop | Out-Null } catch { }
}

Update-List
$list.ShowItemToolTips = $true

# 缺少必要程式：提醒並停用按鈕
$missing = @()
if (-not $BigscreenDir) { $missing += '● 找不到 Bigscreen：請先在 Steam 安裝 Bigscreen（免費）。' }
# 視窗最上面的提示列：新增時其他元件往下移，拿掉時往上移回來
$BarH = 44
function New-TopBar([System.Drawing.Color]$color) {
    foreach ($c in @($form.Controls)) { $c.Top += $BarH }
    $form.Height += $BarH
    $bar = New-Object System.Windows.Forms.Panel
    $bar.Location = New-Object System.Drawing.Point(0, 0)
    $bar.Size = New-Object System.Drawing.Size($form.ClientSize.Width, $BarH)
    $bar.BackColor = $color
    $form.Controls.Add($bar)
    $bar
}
function Remove-TopBar($bar) {
    $y = $bar.Top
    $form.Controls.Remove($bar); $bar.Dispose()
    foreach ($c in @($form.Controls)) { if ($c.Top -gt $y) { $c.Top -= $BarH } }
    $form.Height -= $BarH
}

# 桌面還沒有捷徑：提示列（按「不用了」以後就不再出現）
$ShortcutNo = Join-Path $AppDir 'shortcut_no.txt'
if (-not (Test-Path -LiteralPath $ShortcutPaths[0]) -and -not (Test-Path -LiteralPath $ShortcutNo)) {
    $scBar = New-TopBar ([System.Drawing.Color]::FromArgb(225, 238, 252))
    $lblSc = New-Object System.Windows.Forms.Label
    $lblSc.Text = '在桌面建立捷徑，之後點圖示就能打開'
    $lblSc.ForeColor = [System.Drawing.Color]::FromArgb(20, 70, 140)
    $lblSc.Location = New-Object System.Drawing.Point(15, 12); $lblSc.AutoSize = $true
    $btnSc = New-Object System.Windows.Forms.Button
    $btnSc.Text = '建立捷徑'
    $btnSc.Location = New-Object System.Drawing.Point(410, 7); $btnSc.Size = New-Object System.Drawing.Size(100, 30)
    $btnSc.Add_Click({
        try {
            foreach ($lnk in $ShortcutPaths) { Set-AppShortcut $lnk }
            Remove-TopBar $scBar
        } catch {
            [System.Windows.Forms.MessageBox]::Show("建立捷徑失敗：$($_.Exception.Message)", '建立捷徑') | Out-Null
        }
    })
    $btnScNo = New-Object System.Windows.Forms.Button
    $btnScNo.Text = '不用了'
    $btnScNo.Location = New-Object System.Drawing.Point(520, 7); $btnScNo.Size = New-Object System.Drawing.Size(90, 30)
    $btnScNo.Add_Click({
        Set-Content -LiteralPath $ShortcutNo -Value 'no' -Encoding UTF8
        Remove-TopBar $scBar
    })
    $scBar.Controls.Add($lblSc); $scBar.Controls.Add($btnSc); $scBar.Controls.Add($btnScNo)
}

if (-not $PotPlayer) {
    # 最上面多一行紅字＋安裝按鈕
    $potBar = New-TopBar ([System.Drawing.Color]::FromArgb(255, 235, 235))
    $lblPot = New-Object System.Windows.Forms.Label
    $lblPot.Text = '⚠ 需要安裝 PotPlayer（免費影片播放器）才能播片'
    $lblPot.ForeColor = [System.Drawing.Color]::FromArgb(190, 0, 0)
    $lblPot.Location = New-Object System.Drawing.Point(15, 12); $lblPot.AutoSize = $true
    $btnPot = New-Object System.Windows.Forms.Button
    $btnPot.Text = '安裝 PotPlayer'
    $btnPot.Location = New-Object System.Drawing.Point(470, 7); $btnPot.Size = New-Object System.Drawing.Size(140, 30)
    $btnPot.Add_Click({ Invoke-PotPlayerInstall })
    $potBar.Controls.Add($lblPot); $potBar.Controls.Add($btnPot)
}
if ($missing.Count -gt 0 -or -not $PotPlayer) {
    $btnAdd.Enabled = $false; $btnTest.Enabled = $false; $btnEmergency.Enabled = $false
    $form.Add_Shown({
        if ($missing.Count -gt 0) {
            [System.Windows.Forms.MessageBox]::Show(($missing -join "`n") + "`n`n安裝好之後重新打開這個程式。", '缺少必要程式', 'OK', 'Warning') | Out-Null
        }
        if (-not $PotPlayer) { Invoke-PotPlayerInstall }
    })
}

# 找不到 PotPlayer：用 Windows 內建的 winget 從微軟官方軟體庫安裝；沒有 winget 就開官網
function Invoke-PotPlayerInstall {
    $ans = [System.Windows.Forms.MessageBox]::Show(
        "找不到 PotPlayer（免費影片播放器，播片要用）。`n`n" +
        "【是】自動安裝（從微軟官方軟體庫下載，可能會跳出「是否允許變更」，請按是）`n" +
        "【否】打開 PotPlayer 官網，自己下載安裝`n" +
        "【取消】先不要",
        '安裝 PotPlayer', 'YesNoCancel', 'Question')
    if ($ans -eq 'No') { Start-Process 'https://potplayer.tv/'; return }
    if ($ans -ne 'Yes') { return }
    $winget = Get-Command winget.exe -ErrorAction SilentlyContinue
    if (-not $winget) {
        [System.Windows.Forms.MessageBox]::Show("這台電腦沒有自動安裝工具（winget），幫你打開官網，請下載安裝後重新打開這個程式。", '安裝 PotPlayer') | Out-Null
        Start-Process 'https://potplayer.tv/'; return
    }
    # 不用 -Wait：Windows PowerShell 會連安裝程式另外開的程式（例如裝完自動開的 PotPlayer）一起等，會卡住
    # 只等 winget 本身，畫面不凍結，最多等 10 分鐘；安裝視窗藏起來，進度顯示在紅字列
    $t0 = Get-Date
    $oldText = $lblPot.Text
    $btnPot.Enabled = $false
    $lblPot.Text = '正在安裝 PotPlayer，請稍候（約 1～3 分鐘）'
    $form.Cursor = 'WaitCursor'
    $p = $null
    try {
        $p = Start-Process $Conhost -PassThru -ArgumentList ("--headless `"$($winget.Source)`" " + 'install --id Daum.PotPlayer -e --source winget --silent --disable-interactivity --accept-source-agreements --accept-package-agreements')
        while (-not $p.HasExited -and ((Get-Date) - $t0).TotalMinutes -lt 10) {
            [System.Windows.Forms.Application]::DoEvents()
            Start-Sleep -Milliseconds 200
        }
    } catch { }
    finally { $form.Cursor = 'Default'; $btnPot.Enabled = $true; $lblPot.Text = $oldText }
    if (Find-PotPlayer) {
        # 安裝程式如果裝完自己打開 PotPlayer，幫忙關掉
        Get-Process -Name PotPlayerMini64, PotPlayerMini -ErrorAction SilentlyContinue |
            Where-Object { $_.StartTime -ge $t0 } | ForEach-Object { try { $_.CloseMainWindow() | Out-Null } catch { } }
        [System.Windows.Forms.MessageBox]::Show('PotPlayer 安裝好了，程式會重新打開。', '安裝 PotPlayer') | Out-Null
        Start-HiddenPs "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$PSCommandPath`"" | Out-Null
        $form.Close()
    } else {
        $code = if ($p -and $p.HasExited) { '裝完還是找不到' } else { '等太久' }
        $r = [System.Windows.Forms.MessageBox]::Show("自動安裝沒有成功（$code）。`n要打開 PotPlayer 官網自己下載安裝嗎？", '安裝 PotPlayer', 'YesNo', 'Warning')
        if ($r -eq 'Yes') { Start-Process 'https://potplayer.tv/' }
    }
}

# ===== 檢查更新（打開程式時，連不上就略過）=====
# GitHub 上的 version.txt：第一行版本號，下面幾行是更新內容
function Invoke-UpdateCheck {
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        $wc = New-Object Net.WebClient
        $wc.Encoding = [Text.Encoding]::UTF8
        $nonce = [DateTime]::Now.Ticks
        $info = $wc.DownloadString("$UpdateBase/version.txt?t=$nonce") -split "`r?`n"
        $latest = $info[0].Trim()
        if ([version]$latest -le [version]$AppVersion) { return }
        $notes = ($info | Select-Object -Skip 1 | Where-Object { $_.Trim() }) -join "`n"
        $ask = [System.Windows.Forms.MessageBox]::Show("有新版本 v$latest（目前 v$AppVersion）`n`n$notes`n`n要現在更新嗎？", '有新版本', 'YesNo', 'Information')
        if ($ask -ne 'Yes') { return }

        $bytes = $wc.DownloadData("$UpdateBase/BigscreenScheduler.ps1?t=$nonce")
        $text = [Text.Encoding]::UTF8.GetString($bytes).TrimStart([char]0xFEFF)
        # 確認下載完整、語法正確才換掉
        $tmp = Join-Path $env:TEMP 'BigscreenScheduler_new.ps1'
        [IO.File]::WriteAllText($tmp, $text, (New-Object Text.UTF8Encoding $true))
        $errs = $null; [void][Management.Automation.Language.Parser]::ParseFile($tmp, [ref]$null, [ref]$errs)
        if ($errs.Count -gt 0 -or $text -notmatch "\`$AppVersion\s*=\s*'$([regex]::Escape($latest))'") {
            [System.Windows.Forms.MessageBox]::Show('更新檔下載不完整，這次先不更新。', '更新') | Out-Null; return
        }
        Copy-Item -LiteralPath $PSCommandPath -Destination ($PSCommandPath + '.bak') -Force   # 留一份舊版
        Copy-Item -LiteralPath $tmp -Destination $PSCommandPath -Force
        Remove-Item -LiteralPath $tmp -ErrorAction SilentlyContinue
        Start-HiddenPs "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$PSCommandPath`"" | Out-Null
        $form.Close()
    } catch { }   # 沒網路、GitHub 連不上：照常使用
}
$form.Add_Shown({ $form.Refresh(); Invoke-UpdateCheck })

[void]$form.ShowDialog()

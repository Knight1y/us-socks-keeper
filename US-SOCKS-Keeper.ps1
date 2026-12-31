#requires -Version 5.1
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$KeeperJs  = Join-Path $ScriptDir 'keeper.mjs'
$LogFile   = Join-Path $ScriptDir 'keeper.log'
$PidFile   = Join-Path $ScriptDir 'keeper.pid'
$CfgFile   = Join-Path $ScriptDir 'config.json'
$StateFile = Join-Path $ScriptDir 'ui-state.json'

# ── Portable Node.js auto-discovery ────────────────────────────────────────
function Find-NodeExe {
    $cmd = Get-Command node -ErrorAction SilentlyContinue
    if ($cmd -and (Test-Path $cmd.Source)) { return $cmd.Source }

    $candidates = @(
        (Join-Path $env:ProgramFiles 'nodejs\node.exe'),
        (Join-Path ${env:ProgramFiles(x86)} 'nodejs\node.exe'),
        (Join-Path $env:LOCALAPPDATA 'Programs\nodejs\node.exe'),
        (Join-Path $env:APPDATA 'fnm\aliases\default\node.exe'),
        (Join-Path $env:LOCALAPPDATA 'Volta\bin\node.exe')
    )
    foreach ($c in $candidates) {
        if ($c -and (Test-Path $c)) { return $c }
    }

    # Check common version-manager folders (nvm / workbuddy)
    $globs = @(
        (Join-Path $env:APPDATA 'nvm\*\node.exe'),
        (Join-Path $env:USERPROFILE '.nvm\versions\node\*\bin\node.exe'),
        (Join-Path $env:USERPROFILE '.workbuddy\binaries\node\versions\*\node.exe')
    )
    foreach ($g in $globs) {
        $found = Get-ChildItem -Path $g -ErrorAction SilentlyContinue | Sort-Object FullName -Descending | Select-Object -First 1
        if ($found) { return $found.FullName }
    }
    return ''
}

$NodeExe = Find-NodeExe
if (-not $NodeExe) {
    [System.Windows.Forms.MessageBox]::Show(
        "未检测到 Node.js 环境。`r`n`r`n请先安装 Node.js (LTS 版本，https://nodejs.org/)，然后再双击启动本工具。",
        '缺少运行环境', 'OK', 'Warning'
    ) | Out-Null
    exit 1
}

# Single-instance mutex
$createdNew = $false
$mutex = New-Object System.Threading.Mutex($true, 'Local\Clash_Exit_Front_Keeper_Panel', [ref]$createdNew)
if (-not $createdNew) {
    [System.Windows.Forms.MessageBox]::Show('出口前置守护已经在运行，请看屏幕边缘悬浮球或系统托盘。', '提示', 'OK', 'Information') | Out-Null
    exit 0
}

# ── Regions ────────────────────────────────────────────────────────────────
$script:RegionKeys   = @('JP', 'SG', 'US', 'HK', 'TW', 'ALL')
$script:RegionLabels = @(
    'JP · 日本节点自动备胎',
    'SG · 新加坡节点自动备胎',
    'US · 美国节点自动备胎',
    'HK · 香港节点自动备胎',
    'TW · 台湾节点自动备胎',
    'ALL · 全部节点自动备胎'
)

function Get-RegionIndex([string]$key) {
    $idx = [Array]::IndexOf($script:RegionKeys, $key)
    if ($idx -ge 0) { return $idx }
    return 0
}

# ── Config / Daemon Helpers ────────────────────────────────────────────────
function Load-KeeperConfig {
    try {
        if (Test-Path $CfgFile) {
            $j = Get-Content -Path $CfgFile -Raw -Encoding UTF8 | ConvertFrom-Json
            $ex = if ($j.exitNode) { [string]$j.exitNode } else { '' }
            $gp = if ($j.exitGroup) { [string]$j.exitGroup } else { '' }
            $rg = if ($script:RegionKeys -contains [string]$j.frontRegion) { [string]$j.frontRegion } else { 'JP' }
            return @{ exitNode = $ex; exitGroup = $gp; frontRegion = $rg }
        }
    } catch {}
    return @{ exitNode = ''; exitGroup = ''; frontRegion = 'JP' }
}

function Save-KeeperConfig([string]$exitNode, [string]$exitGroup, [string]$frontRegion) {
    $obj = [ordered]@{
        exitNode    = $exitNode
        exitGroup   = $exitGroup
        frontRegion = $frontRegion
    }
    $json = $obj | ConvertTo-Json
    [System.IO.File]::WriteAllText($CfgFile, $json, (New-Object System.Text.UTF8Encoding($false)))
}

function Get-ShortRegionTag([string]$name, [string]$fallback) {
    if ($name -match '(🇯🇵|日本|\bJP\b|Japan|Tokyo|Osaka|东京|大阪)') { return 'JP' }
    if ($name -match '(🇸🇬|新加坡|狮城|\bSG\b|Singapore)') { return 'SG' }
    if ($name -match '(🇺🇸|美国|\bUS\b|United States|Los Angeles|Seattle|San Jose|New York|洛杉矶|硅谷|圣何塞|西雅图|纽约)') { return 'US' }
    if ($name -match '(🇭🇰|香港|\bHK\b|Hong Kong)') { return 'HK' }
    if ($name -match '(🇹🇼|台湾|\bTW\b|Taiwan|Taipei|台北)') { return 'TW' }
    if ($name -match '(🇰🇷|韩国|\bKR\b|Korea|Seoul|首尔)') { return 'KR' }
    if ($name -match '(🇬🇧|英国|\bUK\b|London|伦敦)') { return 'UK' }
    if ($name -match '(🇩🇪|德国|\bDE\b|Germany|Frankfurt|法兰克福)') { return 'DE' }
    if ($name -match '^SOCKS5') { return 'S5' }
    if ($name -match '^HTTP') { return 'HT' }
    if ($fallback) { return $fallback }
    return '出口'
}

function Get-ShortFrontLabel([string]$full, [string]$regionKey) {
    $tag = Get-ShortRegionTag $full $regionKey
    if ($full -match '(\d{1,3})') {
        $num = $Matches[1].PadLeft(2, '0')
        return "$tag$num"
    }
    return $tag
}

function Get-KeeperProcess {
    if (-not (Test-Path $PidFile)) { return $null }
    try {
        $kpid = [int](Get-Content -Path $PidFile -ErrorAction Stop | Select-Object -First 1).Trim()
        $p = Get-Process -Id $kpid -ErrorAction Stop
        if ($p.ProcessName -match '^node$') { return $p }
    } catch {}
    return $null
}

function Start-KeeperDaemon {
    if (Get-KeeperProcess) { return $true }
    if (-not (Test-Path $NodeExe) -or -not (Test-Path $KeeperJs)) { return $false }
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $NodeExe
    $psi.Arguments = "`"$KeeperJs`" --interval 30 --fails 2"
    $psi.WorkingDirectory = $ScriptDir
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $p = [System.Diagnostics.Process]::Start($psi)
    if ($p) {
        Set-Content -Path $PidFile -Value $p.Id -Encoding ASCII
        return $true
    }
    return $false
}

function Stop-KeeperDaemon {
    $p = Get-KeeperProcess
    if ($p) {
        try { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue } catch {}
    }
    if (Test-Path $PidFile) { Remove-Item -Path $PidFile -Force -ErrorAction SilentlyContinue }
}

# Async queue so sequential commands never collide; supports optional stdin (for credentials)
$script:JobQueue = New-Object System.Collections.Generic.Queue[hashtable]
$script:ActiveJob = $null
function Run-AsyncAction {
    param(
        [string]$File,
        [string]$Arguments,
        [scriptblock]$OnDone,
        [string]$StdinText = ''
    )
    $script:JobQueue.Enqueue(@{ File = $File; Args = $Arguments; Stdin = $StdinText; OnDone = $OnDone })
}

function Pump-AsyncQueue {
    if ($script:ActiveJob -ne $null -or $script:JobQueue.Count -eq 0) { return }
    $next = $script:JobQueue.Dequeue()
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $next.File
    $psi.Arguments = $next.Args
    $psi.WorkingDirectory = $ScriptDir
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8
    if ($next.Stdin) {
        $psi.RedirectStandardInput = $true
    }
    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    [void]$proc.Start()
    if ($next.Stdin) {
        $bytes = (New-Object System.Text.UTF8Encoding($false)).GetBytes([string]$next.Stdin)
        $proc.StandardInput.BaseStream.Write($bytes, 0, $bytes.Length)
        $proc.StandardInput.BaseStream.Flush()
        $proc.StandardInput.Close()
    }
    $script:ActiveJob = @{
        Proc    = $proc
        OutTask = $proc.StandardOutput.ReadToEndAsync()
        ErrTask = $proc.StandardError.ReadToEndAsync()
        OnDone  = $next.OnDone
    }
}

function New-RoundPath([float]$x, [float]$y, [float]$w, [float]$h, [float]$r) {
    $path = New-Object System.Drawing.Drawing2D.GraphicsPath
    $d = [Math]::Min([Math]::Min($w, $h), $r * 2)
    $path.AddArc($x, $y, $d, $d, 180, 90)
    $path.AddArc($x + $w - $d, $y, $d, $d, 270, 90)
    $path.AddArc($x + $w - $d, $y + $h - $d, $d, $d, 0, 90)
    $path.AddArc($x, $y + $h - $d, $d, $d, 90, 90)
    $path.CloseFigure()
    return $path
}

function Apply-RoundRegion($ctrl, [int]$radius) {
    $p = New-RoundPath 0 0 $ctrl.Width $ctrl.Height $radius
    if ($ctrl.Region) { $ctrl.Region.Dispose() }
    $ctrl.Region = New-Object System.Drawing.Region($p)
    $p.Dispose()
}

# ── Quick-Paste Proxy Parser (URL or host:port[:user:pass]) ────────────────
function Parse-ProxyText([string]$raw) {
    $s = ([string]$raw).Trim().Trim('"').Trim("'")
    if (-not $s) { return $null }

    $proto = 'socks5'
    $user = ''
    $pass = ''
    $hostAddr = ''
    $port = ''

    # Format 1: scheme://[user[:pass]@]host:port[/...]
    if ($s -match '^(?<scheme>socks5h?|socks|http|https)://(?<body>.+)$') {
        $sc = $Matches['scheme'].ToLower()
        $rawBody = $Matches['body']
        $proto = if ($sc.StartsWith('http')) { 'http' } else { 'socks5' }
        $body = $rawBody -replace '/.*$', ''
        $atIdx = $body.LastIndexOf('@')
        if ($atIdx -ge 0) {
            $auth = $body.Substring(0, $atIdx)
            $hostPort = $body.Substring($atIdx + 1)
            $cIdx = $auth.IndexOf(':')
            if ($cIdx -ge 0) {
                $user = [Uri]::UnescapeDataString($auth.Substring(0, $cIdx))
                $pass = [Uri]::UnescapeDataString($auth.Substring($cIdx + 1))
            } else {
                $user = [Uri]::UnescapeDataString($auth)
            }
        } else {
            $hostPort = $body
        }
        if ($hostPort -match '^\[([^\]]+)\]:(\d+)$') {
            $hostAddr = $Matches[1]; $port = $Matches[2]
        } elseif ($hostPort -match '^([^:]+):(\d+)$') {
            $hostAddr = $Matches[1]; $port = $Matches[2]
        } else {
            return $null
        }
        return @{ type = $proto; server = $hostAddr; port = $port; username = $user; password = $pass }
    }

    # Format 2: host:port:user:pass  or  host:port
    $parts = $s.Split(':')
    if ($parts.Length -eq 2 -and $parts[1] -match '^\d+$') {
        return @{ type = 'socks5'; server = $parts[0].Trim(); port = $parts[1].Trim(); username = ''; password = '' }
    }
    if ($parts.Length -ge 4 -and $parts[1] -match '^\d+$') {
        $restPass = ($parts[3..($parts.Length - 1)] -join ':')
        return @{
            type     = 'socks5'
            server   = $parts[0].Trim()
            port     = $parts[1].Trim()
            username = $parts[2]
            password = $restPass
        }
    }
    return $null
}

# ── Palette & Fonts ────────────────────────────────────────────────────────
$cBg      = [System.Drawing.Color]::FromArgb(18, 22, 30)
$cCard    = [System.Drawing.Color]::FromArgb(26, 32, 44)
$cCardHi  = [System.Drawing.Color]::FromArgb(34, 42, 58)
$cLogBg   = [System.Drawing.Color]::FromArgb(12, 14, 20)
$cInputBg = [System.Drawing.Color]::FromArgb(22, 27, 38)
$cBorder  = [System.Drawing.Color]::FromArgb(48, 58, 78)
$cText    = [System.Drawing.Color]::FromArgb(236, 240, 248)
$cMuted   = [System.Drawing.Color]::FromArgb(148, 160, 182)
$cBlue    = [System.Drawing.Color]::FromArgb(56, 139, 253)
$cBlueHi  = [System.Drawing.Color]::FromArgb(88, 166, 255)
$cTeal    = [System.Drawing.Color]::FromArgb(20, 164, 148)
$cTealHi  = [System.Drawing.Color]::FromArgb(36, 188, 170)
$cGreen   = [System.Drawing.Color]::FromArgb(34, 197, 94)
$cGreenHi = [System.Drawing.Color]::FromArgb(52, 211, 110)
$cRed     = [System.Drawing.Color]::FromArgb(239, 68, 68)
$cRedHi   = [System.Drawing.Color]::FromArgb(248, 95, 95)
$cAmber   = [System.Drawing.Color]::FromArgb(245, 158, 11)
$cSlate   = [System.Drawing.Color]::FromArgb(48, 56, 72)
$cSlateHi = [System.Drawing.Color]::FromArgb(64, 74, 96)

$fTitle   = New-Object System.Drawing.Font('Microsoft YaHei UI', 10.0, [System.Drawing.FontStyle]::Bold)
$fPillBig = New-Object System.Drawing.Font('Microsoft YaHei UI', 8.8, [System.Drawing.FontStyle]::Bold)
$fPillSub = New-Object System.Drawing.Font('Consolas', 7.3)
$fBold    = New-Object System.Drawing.Font('Microsoft YaHei UI', 9.0, [System.Drawing.FontStyle]::Bold)
$fNode    = New-Object System.Drawing.Font('Consolas', 9.2, [System.Drawing.FontStyle]::Bold)
$fBtn     = New-Object System.Drawing.Font('Microsoft YaHei UI', 8.5, [System.Drawing.FontStyle]::Bold)
$fSmall   = New-Object System.Drawing.Font('Microsoft YaHei UI', 7.9)
$fMono    = New-Object System.Drawing.Font('Consolas', 7.6)

# ── Shared Live State ──────────────────────────────────────────────────────
$initCfg = Load-KeeperConfig
$script:State = @{
    Running      = $false
    Pid          = 0
    FrontRegion  = $initCfg.frontRegion
    FrontShort   = "$($initCfg.frontRegion)--"
    FrontFull    = '检测中...'
    FrontMs      = '--'
    Chainable    = $true
    ExitGroup    = $initCfg.exitGroup
    ExitNode     = $initCfg.exitNode
    ExitShort    = (Get-ShortRegionTag $initCfg.exitNode '出口')
    ExitMs       = '--'
    ExitLocked   = $true
    TunText      = '-'
    PublicIp     = '点击查询'
    Health       = 'idle'
    LastLogLen   = -1
    NodesLoaded  = $false
    DialogOpen   = $false
    CustomNodes  = (New-Object 'System.Collections.Generic.HashSet[string]')
}

$script:Dock = @{
    Edge      = 'right'
    Y         = 220
    Hidden    = $false
    Pinned    = $false
    LeaveAt       = [DateTime]::MinValue
    DrawerLeaveAt = [DateTime]::MinValue
    Dragging      = $false
    DragMoved     = $false
    DragOffX      = 0
    DragOffY      = 0
    PeekW         = 14
    SnapDist      = 30
    TargetX       = 0
    Animating     = $false
}

function Load-UiState {
    if (-not (Test-Path $StateFile)) { return }
    try {
        $j = Get-Content -Path $StateFile -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($j.edge -in @('left','right','none')) { $script:Dock.Edge = $j.edge }
        if ($j.y -is [int] -or $j.y -is [long]) { $script:Dock.Y = [int]$j.y }
    } catch {}
}

function Save-UiState {
    try {
        @{ edge = $script:Dock.Edge; y = $pill.Top } | ConvertTo-Json | Set-Content -Path $StateFile -Encoding UTF8
    } catch {}
}

Load-UiState

# ── 1) Floating Mini Pill ──────────────────────────────────────────────────
$PILL_W = 128
$PILL_H = 44

$pill = New-Object System.Windows.Forms.Form
$pill.FormBorderStyle = 'None'
$pill.ShowInTaskbar = $false
$pill.TopMost = $true
$pill.StartPosition = 'Manual'
$pill.Size = New-Object System.Drawing.Size($PILL_W, $PILL_H)
$pill.BackColor = $cBg
$pill.Opacity = 0.94
$pill.Cursor = 'Hand'
$propDB = [System.Windows.Forms.Control].GetProperty('DoubleBuffered', [System.Reflection.BindingFlags]'NonPublic,Instance')
$propDB.SetValue($pill, $true, $null)
Apply-RoundRegion $pill 22

$workArea = [System.Windows.Forms.Screen]::PrimaryScreen.WorkingArea
$initY = [Math]::Max($workArea.Top + 12, [Math]::Min($workArea.Bottom - $PILL_H - 12, $script:Dock.Y))
if ($script:Dock.Edge -eq 'left') {
    $pill.Location = New-Object System.Drawing.Point($workArea.Left, $initY)
} else {
    $script:Dock.Edge = 'right'
    $pill.Location = New-Object System.Drawing.Point(($workArea.Right - $PILL_W), $initY)
}

function Get-StatusColor {
    switch ($script:State.Health) {
        'ok'   { return $cGreen }
        'busy' { return $cBlue }
        'warn' { return $cAmber }
        default {
            if ($script:State.Running) { return $cGreen }
            return $cMuted
        }
    }
}

$pill.Add_Paint({
    param($s, $e)
    $g = $e.Graphics
    $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
    $g.TextRenderingHint = [System.Drawing.Text.TextRenderingHint]::ClearTypeGridFit
    $dotColor = Get-StatusColor

    $rect = New-Object System.Drawing.Rectangle(0, 0, $pill.Width, $pill.Height)
    $brush = New-Object System.Drawing.Drawing2D.LinearGradientBrush(
        $rect,
        [System.Drawing.Color]::FromArgb(30, 38, 54),
        [System.Drawing.Color]::FromArgb(16, 20, 28),
        90
    )
    $g.FillRectangle($brush, $rect)
    $brush.Dispose()

    $borderCol = if ($script:State.Running) {
        [System.Drawing.Color]::FromArgb(155, $dotColor.R, $dotColor.G, $dotColor.B)
    } else { $cBorder }
    $bp = New-RoundPath 0.75 0.75 ($pill.Width - 1.5) ($pill.Height - 1.5) 21.5
    $pen = New-Object System.Drawing.Pen($borderCol, 1.5)
    $g.DrawPath($pen, $bp)
    $pen.Dispose(); $bp.Dispose()

    if ($script:Dock.Hidden) {
        $stripX = if ($script:Dock.Edge -eq 'right') { 2 } else { $pill.Width - 6 }
        $sb = New-Object System.Drawing.SolidBrush($dotColor)
        $sp = New-RoundPath $stripX 10 4 ($pill.Height - 20) 2
        $g.FillPath($sb, $sp)
        $sp.Dispose(); $sb.Dispose()
        return
    }

    $halo = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(55, $dotColor.R, $dotColor.G, $dotColor.B))
    $g.FillEllipse($halo, 10, 12, 20, 20)
    $halo.Dispose()
    $db = New-Object System.Drawing.SolidBrush($dotColor)
    $g.FillEllipse($db, 15, 17, 10, 10)
    $db.Dispose()

    $exTag = $script:State.ExitShort
    $topTxt = if ($script:State.Health -eq 'busy') {
        '处理切换中'
    } elseif ($script:State.ExitMs -ne '--' -and $script:State.ExitMs -ne 'TIMEOUT') {
        "$exTag  $($script:State.ExitMs)ms"
    } elseif ($script:State.ExitMs -eq 'TIMEOUT') {
        "$exTag  超时!"
    } else {
        "$exTag  守护"
    }
    $subTxt = if (-not $script:State.Running) {
        '已暂停 · 点击打开'
    } elseif ($script:State.Chainable) {
        "$($script:State.FrontShort) · $($script:State.FrontMs)ms"
    } else {
        '直连 · 无前置'
    }
    $tb = New-Object System.Drawing.SolidBrush($cText)
    $mb = New-Object System.Drawing.SolidBrush($cMuted)
    $g.DrawString($topTxt, $fPillBig, $tb, 35, 7)
    $g.DrawString($subTxt, $fPillSub, $mb, 36, 24)
    $tb.Dispose(); $mb.Dispose()
})

# ── 2) Pop-out Sleek Drawer Card ───────────────────────────────────────────
$DRW_W = 336
$DRW_H = 480

$drawer = New-Object System.Windows.Forms.Form
$drawer.FormBorderStyle = 'None'
$drawer.ShowInTaskbar = $false
$drawer.TopMost = $true
$drawer.StartPosition = 'Manual'
$drawer.Size = New-Object System.Drawing.Size($DRW_W, $DRW_H)
$drawer.BackColor = $cBg
$drawer.Opacity = 0.96
$propDB.SetValue($drawer, $true, $null)
Apply-RoundRegion $drawer 14

$drawer.Add_Paint({
    param($s, $e)
    $g = $e.Graphics
    $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
    $bp = New-RoundPath 0.6 0.6 ($drawer.Width - 1.2) ($drawer.Height - 1.2) 13.5
    $pen = New-Object System.Drawing.Pen($cBorder, 1.2)
    $g.DrawPath($pen, $bp)
    $pen.Dispose(); $bp.Dispose()
    $ab = New-Object System.Drawing.SolidBrush((Get-StatusColor))
    $g.FillRectangle($ab, 20, 0, 56, 3)
    $ab.Dispose()
})

$lblDTitle = New-Object System.Windows.Forms.Label
$lblDTitle.Text = '出口锁死 · 前置守护'
$lblDTitle.Font = $fTitle
$lblDTitle.ForeColor = $cText
$lblDTitle.Location = New-Object System.Drawing.Point(16, 13)
$lblDTitle.Size = New-Object System.Drawing.Size(200, 22)
$lblDTitle.BackColor = 'Transparent'
$lblDTitle.Cursor = 'SizeAll'
$drawer.Controls.Add($lblDTitle)

function New-IconBtn([string]$txt, [int]$x, [int]$y, [int]$w, [int]$h) {
    $b = New-Object System.Windows.Forms.Button
    $b.Text = $txt
    $b.Location = New-Object System.Drawing.Point($x, $y)
    $b.Size = New-Object System.Drawing.Size($w, $h)
    $b.FlatStyle = 'Flat'
    $b.FlatAppearance.BorderSize = 0
    $b.FlatAppearance.MouseOverBackColor = $cCardHi
    $b.BackColor = $cBg
    $b.ForeColor = $cMuted
    $b.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9.0)
    $b.Cursor = 'Hand'
    return $b
}

$btnFold = New-IconBtn '−' 298 10 28 26
$drawer.Controls.Add($btnFold)

$tt = New-Object System.Windows.Forms.ToolTip
$tt.SetToolTip($btnFold, '收起为悬浮球')

# Hero Route Card
$heroCard = New-Object System.Windows.Forms.Panel
$heroCard.Location = New-Object System.Drawing.Point(14, 44)
$heroCard.Size = New-Object System.Drawing.Size(308, 108)
$heroCard.BackColor = $cCard
$propDB.SetValue($heroCard, $true, $null)
Apply-RoundRegion $heroCard 11
$drawer.Controls.Add($heroCard)

$heroCard.Add_Paint({
    param($s, $e)
    $g = $e.Graphics
    $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
    $g.TextRenderingHint = [System.Drawing.Text.TextRenderingHint]::ClearTypeGridFit
    $dc = Get-StatusColor

    $bp = New-RoundPath 0.5 0.5 ($heroCard.Width - 1) ($heroCard.Height - 1) 10.5
    $pen = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb(44, 54, 72), 1)
    $g.DrawPath($pen, $bp)
    $pen.Dispose(); $bp.Dispose()

    $db = New-Object System.Drawing.SolidBrush($dc)
    $g.FillEllipse($db, 14, 14, 8, 8)
    $db.Dispose()
    $stateStr = if ($script:State.Running) { "守护运行中 · PID $($script:State.Pid)" } else { '守护已停止' }
    $sb = New-Object System.Drawing.SolidBrush($(if ($script:State.Running) { $cGreen } else { $cMuted }))
    $g.DrawString($stateStr, $fBold, $sb, 26, 9)
    $sb.Dispose()

    $jpBox = New-RoundPath 12 36 120 36 8
    $usBox = New-RoundPath 176 36 120 36 8
    $boxFill = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(18, 22, 32))
    $g.FillPath($boxFill, $jpBox)
    $g.FillPath($boxFill, $usBox)
    $boxFill.Dispose()

    $jpPen = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb(62, 74, 96), 1)
    $usPen = New-Object System.Drawing.Pen($(if ($script:State.ExitLocked) { $cBlue } else { $cAmber }), 1.2)
    $g.DrawPath($jpPen, $jpBox)
    $g.DrawPath($usPen, $usBox)
    $jpPen.Dispose(); $usPen.Dispose(); $jpBox.Dispose(); $usBox.Dispose()

    $ap = New-Object System.Drawing.Pen($cMuted, 1.5)
    $g.DrawLine($ap, 138, 54, 168, 54)
    $g.DrawLine($ap, 162, 49, 168, 54)
    $g.DrawLine($ap, 162, 59, 168, 54)
    $ap.Dispose()

    $tb = New-Object System.Drawing.SolidBrush($cText)
    $mb = New-Object System.Drawing.SolidBrush($cMuted)
    $gb = New-Object System.Drawing.SolidBrush($(if ($script:State.ExitMs -eq 'TIMEOUT') { $cRed } else { $cGreen }))
    if ($script:State.Chainable) {
        $g.DrawString("前置 $($script:State.FrontShort)", $fNode, $tb, 22, 41)
        $g.DrawString("$($script:State.FrontMs) ms", $fPillSub, $mb, 23, 57)
    } else {
        $g.DrawString('直连机场', $fNode, $tb, 22, 41)
        $g.DrawString('无前置跳板', $fPillSub, $mb, 23, 57)
    }
    $g.DrawString("出口 $($script:State.ExitShort)", $fNode, $tb, 186, 41)
    $g.DrawString("$($script:State.ExitMs) ms", $fPillSub, $gb, 187, 57)
    $tb.Dispose(); $mb.Dispose(); $gb.Dispose()

    $mb2 = New-Object System.Drawing.SolidBrush($cMuted)
    $shortTarget = if ($script:State.ExitNode) { $script:State.ExitNode } else { '自动检测' }
    if ($shortTarget.Length -gt 26) { $shortTarget = $shortTarget.Substring(0, 26) + '...' }
    $lockTxt = if ($script:State.ExitLocked) { "锁定: $shortTarget" } else { '⚠ 未锁目标出口' }
    $g.DrawString("TUN: $($script:State.TunText)  ·  $lockTxt", $fPillSub, $mb2, 14, 83)
    $mb2.Dispose()
})

# ── Exit Node & Front Region Selector Card ─────────────────────────────────
$selCard = New-Object System.Windows.Forms.Panel
$selCard.Location = New-Object System.Drawing.Point(14, 159)
$selCard.Size = New-Object System.Drawing.Size(308, 100)
$selCard.BackColor = $cCard
Apply-RoundRegion $selCard 10
$drawer.Controls.Add($selCard)

$lblSelExit = New-Object System.Windows.Forms.Label
$lblSelExit.Text = '目标出口'
$lblSelExit.ForeColor = $cMuted
$lblSelExit.Font = $fSmall
$lblSelExit.Location = New-Object System.Drawing.Point(10, 11)
$lblSelExit.Size = New-Object System.Drawing.Size(52, 18)
$selCard.Controls.Add($lblSelExit)

$cmbExit = New-Object System.Windows.Forms.ComboBox
$cmbExit.DropDownStyle = 'DropDownList'
$cmbExit.FlatStyle = 'Flat'
$cmbExit.BackColor = $cInputBg
$cmbExit.ForeColor = $cText
$cmbExit.Font = $fSmall
$cmbExit.DropDownWidth = 280
$cmbExit.Location = New-Object System.Drawing.Point(64, 8)
$cmbExit.Size = New-Object System.Drawing.Size(234, 24)
if ($script:State.ExitNode) {
    [void]$cmbExit.Items.Add($script:State.ExitNode)
    $cmbExit.SelectedIndex = 0
}
$selCard.Controls.Add($cmbExit)

$lblSelFront = New-Object System.Windows.Forms.Label
$lblSelFront.Text = '前置地区'
$lblSelFront.ForeColor = $cMuted
$lblSelFront.Font = $fSmall
$lblSelFront.Location = New-Object System.Drawing.Point(10, 40)
$lblSelFront.Size = New-Object System.Drawing.Size(52, 18)
$selCard.Controls.Add($lblSelFront)

$cmbRegion = New-Object System.Windows.Forms.ComboBox
$cmbRegion.DropDownStyle = 'DropDownList'
$cmbRegion.FlatStyle = 'Flat'
$cmbRegion.BackColor = $cInputBg
$cmbRegion.ForeColor = $cText
$cmbRegion.Font = $fSmall
$cmbRegion.Location = New-Object System.Drawing.Point(64, 37)
$cmbRegion.Size = New-Object System.Drawing.Size(234, 24)
[void]$cmbRegion.Items.AddRange($script:RegionLabels)
$cmbRegion.SelectedIndex = Get-RegionIndex $script:State.FrontRegion
$selCard.Controls.Add($cmbRegion)

function New-RoundBtn([string]$txt, [int]$x, [int]$y, [int]$w, [int]$h, [System.Drawing.Color]$bg, [System.Drawing.Color]$bgHi) {
    $b = New-Object System.Windows.Forms.Button
    $b.Text = $txt
    $b.Location = New-Object System.Drawing.Point($x, $y)
    $b.Size = New-Object System.Drawing.Size($w, $h)
    $b.FlatStyle = 'Flat'
    $b.FlatAppearance.BorderSize = 0
    $b.FlatAppearance.MouseOverBackColor = $bgHi
    $b.FlatAppearance.MouseDownBackColor = $bg
    $b.BackColor = $bg
    $b.ForeColor = [System.Drawing.Color]::White
    $b.Font = $fBtn
    $b.Cursor = 'Hand'
    Apply-RoundRegion $b 8
    return $b
}

$btnApply  = New-RoundBtn '应用' 10 66 91 26 $cBlue $cBlueHi
$btnAdd    = New-RoundBtn '＋ 添加' 108 66 92 26 $cTeal $cTealHi
$btnDelete = New-RoundBtn '删除' 207 66 91 26 $cSlate $cRedHi
$selCard.Controls.AddRange(@($btnApply, $btnAdd, $btnDelete))
$tt.SetToolTip($btnApply, '保存并立即切换出口节点与前置地区（写入 config.json）')
$tt.SetToolTip($btnAdd, '直接添加新的 SOCKS5 / HTTP 节点到 Clash（自动持久化并热加载）')
$tt.SetToolTip($btnDelete, '删除当前选中的自定义节点（从扩展代理与运行配置移除）')

# ── Action Buttons ─────────────────────────────────────────────────────────
$btnToggle  = New-RoundBtn '▶ 启动守护' 14 267 149 34 $cGreen $cGreenHi
$btnFastest = New-RoundBtn '⚡ 切最快前置' 173 267 149 34 $cBlue $cBlueHi
$btnRefresh = New-RoundBtn '↻ 刷新节点/状态' 14 308 149 30 $cSlate $cSlateHi
$btnIp      = New-RoundBtn '🌐 查出口 IP' 173 308 149 30 $cSlate $cSlateHi
$drawer.Controls.AddRange(@($btnToggle, $btnFastest, $btnRefresh, $btnIp))

$lblIp = New-Object System.Windows.Forms.Label
$lblIp.Text = '实测出口 IP：点击右侧按钮查询'
$lblIp.ForeColor = $cMuted
$lblIp.Font = $fPillSub
$lblIp.Location = New-Object System.Drawing.Point(16, 345)
$lblIp.Size = New-Object System.Drawing.Size(304, 16)
$drawer.Controls.Add($lblIp)

$lblLogHdr = New-Object System.Windows.Forms.Label
$lblLogHdr.Text = '实时日志（最近 30 行）'
$lblLogHdr.ForeColor = $cMuted
$lblLogHdr.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 7.8)
$lblLogHdr.Location = New-Object System.Drawing.Point(16, 364)
$lblLogHdr.Size = New-Object System.Drawing.Size(200, 16)
$drawer.Controls.Add($lblLogHdr)

$logWrap = New-Object System.Windows.Forms.Panel
$logWrap.Location = New-Object System.Drawing.Point(14, 382)
$logWrap.Size = New-Object System.Drawing.Size(308, 84)
$logWrap.BackColor = $cLogBg
Apply-RoundRegion $logWrap 8
$drawer.Controls.Add($logWrap)

$txtLog = New-Object System.Windows.Forms.TextBox
$txtLog.Multiline = $true
$txtLog.ReadOnly = $true
$txtLog.ScrollBars = 'Vertical'
$txtLog.BorderStyle = 'None'
$txtLog.BackColor = $cLogBg
$txtLog.ForeColor = [System.Drawing.Color]::FromArgb(186, 198, 220)
$txtLog.Font = $fMono
$txtLog.Location = New-Object System.Drawing.Point(8, 6)
$txtLog.Size = New-Object System.Drawing.Size(292, 72)
$logWrap.Controls.Add($txtLog)

# ── Tray Icon ──────────────────────────────────────────────────────────────
$tray = New-Object System.Windows.Forms.NotifyIcon
$tray.Icon = [System.Drawing.SystemIcons]::Shield
$tray.Text = '出口前置守护'
$tray.Visible = $true

$menu = New-Object System.Windows.Forms.ContextMenuStrip
$miShow    = $menu.Items.Add('打开抽屉面板')
$miAdd     = $menu.Items.Add('＋ 添加 SOCKS5/HTTP 节点')
$miToggle  = $menu.Items.Add('启动守护')
$miFastest = $menu.Items.Add('切最快前置')
$miReset   = $menu.Items.Add('重置悬浮球到右上角')
$menu.Items.Add('-') | Out-Null
$miExit    = $menu.Items.Add('彻底退出')
$tray.ContextMenuStrip = $menu

# ── 3) Add SOCKS5 / HTTP Proxy Modal Dialog ────────────────────────────────
function Show-AddProxyDialog {
    if ($script:State.DialogOpen) { return }
    $script:State.DialogOpen = $true

    $dlg = New-Object System.Windows.Forms.Form
    $dlg.Text = '添加代理节点'
    $dlg.FormBorderStyle = 'None'
    $dlg.StartPosition = 'CenterScreen'
    $dlg.TopMost = $true
    $dlg.ShowInTaskbar = $false
    $dlg.Size = New-Object System.Drawing.Size(356, 422)
    $dlg.BackColor = $cBg
    $dlg.Opacity = 0.98
    $propDB.SetValue($dlg, $true, $null)
    Apply-RoundRegion $dlg 14

    $dlg.Add_Paint({
        param($s, $e)
        $g = $e.Graphics
        $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
        $bp = New-RoundPath 0.6 0.6 ($dlg.Width - 1.2) ($dlg.Height - 1.2) 13.5
        $pen = New-Object System.Drawing.Pen($cBorder, 1.3)
        $g.DrawPath($pen, $bp)
        $pen.Dispose(); $bp.Dispose()
        $ab = New-Object System.Drawing.SolidBrush($cTeal)
        $g.FillRectangle($ab, 20, 0, 56, 3)
        $ab.Dispose()
    })

    $dTitle = New-Object System.Windows.Forms.Label
    $dTitle.Text = '＋ 添加代理节点（写入 Clash 持久生效）'
    $dTitle.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9.5, [System.Drawing.FontStyle]::Bold)
    $dTitle.ForeColor = $cText
    $dTitle.Location = New-Object System.Drawing.Point(16, 13)
    $dTitle.Size = New-Object System.Drawing.Size(290, 22)
    $dTitle.Cursor = 'SizeAll'
    $dlg.Controls.Add($dTitle)

    $dClose = New-IconBtn '×' 316 10 28 26
    $dClose.Add_Click({ $dlg.Close() })
    $dlg.Controls.Add($dClose)

    # Draggable dialog header
    $script:dDragTmp = $false; $script:dOffTmp = New-Object System.Drawing.Point(0, 0)
    $dTitle.Add_MouseDown({ param($s,$e) if ($e.Button -eq 'Left') { $script:dDragTmp = $true; $cur = [System.Windows.Forms.Cursor]::Position; $script:dOffTmp = New-Object System.Drawing.Point(($cur.X - $dlg.Left), ($cur.Y - $dlg.Top)) } })
    $dTitle.Add_MouseMove({ if ($script:dDragTmp) { $cur = [System.Windows.Forms.Cursor]::Position; $dlg.Location = New-Object System.Drawing.Point(($cur.X - $script:dOffTmp.X), ($cur.Y - $script:dOffTmp.Y)) } })
    $dTitle.Add_MouseUp({ $script:dDragTmp = $false })

    function New-FieldLabel([string]$txt, [int]$x, [int]$y, [int]$w = 64) {
        $l = New-Object System.Windows.Forms.Label
        $l.Text = $txt
        $l.ForeColor = $cMuted
        $l.Font = $fSmall
        $l.Location = New-Object System.Drawing.Point($x, $y)
        $l.Size = New-Object System.Drawing.Size($w, 18)
        return $l
    }

    function New-DarkInput([int]$x, [int]$y, [int]$w, [int]$h = 24) {
        $tb = New-Object System.Windows.Forms.TextBox
        $tb.BorderStyle = 'FixedSingle'
        $tb.BackColor = $cInputBg
        $tb.ForeColor = $cText
        $tb.Font = New-Object System.Drawing.Font('Consolas', 8.8)
        $tb.Location = New-Object System.Drawing.Point($x, $y)
        $tb.Size = New-Object System.Drawing.Size($w, $h)
        return $tb
    }

    # Quick-paste card
    $pCard = New-Object System.Windows.Forms.Panel
    $pCard.Location = New-Object System.Drawing.Point(16, 44)
    $pCard.Size = New-Object System.Drawing.Size(324, 62)
    $pCard.BackColor = $cCard
    Apply-RoundRegion $pCard 10
    $dlg.Controls.Add($pCard)

    $pHint = New-FieldLabel '快捷粘贴（支持 socks5://user:pass@ip:port 或 ip:port:user:pass）' 10 7 304
    $pHint.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 7.3)
    $pCard.Controls.Add($pHint)

    $txtPaste = New-DarkInput 10 29 246 23
    $btnParse = New-RoundBtn '解析' 264 28 50 25 $cBlue $cBlueHi
    $pCard.Controls.AddRange(@($txtPaste, $btnParse))

    # Main form card
    $fCard = New-Object System.Windows.Forms.Panel
    $fCard.Location = New-Object System.Drawing.Point(16, 116)
    $fCard.Size = New-Object System.Drawing.Size(324, 214)
    $fCard.BackColor = $cCard
    Apply-RoundRegion $fCard 10
    $dlg.Controls.Add($fCard)

    $fCard.Controls.Add((New-FieldLabel '协议' 12 14 52))
    $cmbProto = New-Object System.Windows.Forms.ComboBox
    $cmbProto.DropDownStyle = 'DropDownList'
    $cmbProto.FlatStyle = 'Flat'
    $cmbProto.BackColor = $cInputBg
    $cmbProto.ForeColor = $cText
    $cmbProto.Font = $fSmall
    $cmbProto.Location = New-Object System.Drawing.Point(72, 11)
    $cmbProto.Size = New-Object System.Drawing.Size(96, 23)
    [void]$cmbProto.Items.AddRange(@('socks5', 'http'))
    $cmbProto.SelectedIndex = 0
    $fCard.Controls.Add($cmbProto)

    $chkUdp = New-Object System.Windows.Forms.CheckBox
    $chkUdp.Text = '开启 UDP'
    $chkUdp.ForeColor = $cMuted
    $chkUdp.Font = $fSmall
    $chkUdp.Location = New-Object System.Drawing.Point(190, 12)
    $chkUdp.Size = New-Object System.Drawing.Size(110, 20)
    $fCard.Controls.Add($chkUdp)

    $fCard.Controls.Add((New-FieldLabel '节点名称' 12 46 56))
    $txtName = New-DarkInput 72 43 238
    $fCard.Controls.Add($txtName)
    $tt.SetToolTip($txtName, '可留空，留空会自动命名为 SOCKS5 IP:端口')

    $fCard.Controls.Add((New-FieldLabel '服务器 *' 12 78 56))
    $txtServer = New-DarkInput 72 75 154
    $fCard.Controls.Add($txtServer)

    $fCard.Controls.Add((New-FieldLabel '端口 *' 232 78 40))
    $txtPort = New-DarkInput 270 75 40
    $fCard.Controls.Add($txtPort)

    $fCard.Controls.Add((New-FieldLabel '用户名' 12 110 56))
    $txtUser = New-DarkInput 72 107 238
    $fCard.Controls.Add($txtUser)

    $fCard.Controls.Add((New-FieldLabel '密码' 12 142 56))
    $txtPass = New-DarkInput 72 139 206
    $txtPass.UseSystemPasswordChar = $true
    $fCard.Controls.Add($txtPass)

    $btnEye = New-RoundBtn '显' 282 139 28 24 $cSlate $cSlateHi
    $btnEye.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 7.4)
    $btnEye.Add_Click({
        $txtPass.UseSystemPasswordChar = -not $txtPass.UseSystemPasswordChar
        $btnEye.Text = if ($txtPass.UseSystemPasswordChar) { '显' } else { '隐' }
    })
    $fCard.Controls.Add($btnEye)

    $chkAutoFront = New-Object System.Windows.Forms.CheckBox
    $chkAutoFront.Text = '自动挂载当前地区最快前置跳板'
    $chkAutoFront.ForeColor = $cText
    $chkAutoFront.Font = $fSmall
    $chkAutoFront.Checked = $true
    $chkAutoFront.Location = New-Object System.Drawing.Point(14, 170)
    $chkAutoFront.Size = New-Object System.Drawing.Size(296, 19)
    $fCard.Controls.Add($chkAutoFront)

    $chkSetActive = New-Object System.Windows.Forms.CheckBox
    $chkSetActive.Text = '添加后立即设为目标出口并锁定'
    $chkSetActive.ForeColor = $cText
    $chkSetActive.Font = $fSmall
    $chkSetActive.Checked = $true
    $chkSetActive.Location = New-Object System.Drawing.Point(14, 191)
    $chkSetActive.Size = New-Object System.Drawing.Size(296, 19)
    $fCard.Controls.Add($chkSetActive)

    $lblMsg = New-Object System.Windows.Forms.Label
    $lblMsg.Text = '提示：账号密码仅通过内存管道传给 Clash，不写入日志或命令行。'
    $lblMsg.ForeColor = $cMuted
    $lblMsg.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 7.4)
    $lblMsg.Location = New-Object System.Drawing.Point(18, 338)
    $lblMsg.Size = New-Object System.Drawing.Size(320, 32)
    $dlg.Controls.Add($lblMsg)

    $btnCancel = New-RoundBtn '取消' 16 378 104 32 $cSlate $cSlateHi
    $btnSave   = New-RoundBtn '保存并生效' 130 378 210 32 $cTeal $cTealHi
    $btnCancel.Add_Click({ $dlg.Close() })
    $dlg.Controls.AddRange(@($btnCancel, $btnSave))

    $btnParse.Add_Click({
        $parsed = Parse-ProxyText $txtPaste.Text
        if (-not $parsed) {
            $lblMsg.ForeColor = $cAmber
            $lblMsg.Text = '无法识别格式，请按 socks5://user:pass@ip:port 或 ip:port:user:pass 输入。'
            return
        }
        $cmbProto.SelectedIndex = if ($parsed.type -eq 'http') { 1 } else { 0 }
        $txtServer.Text = $parsed.server
        $txtPort.Text   = $parsed.port
        $txtUser.Text   = $parsed.username
        $txtPass.Text   = $parsed.password
        if (-not $txtName.Text.Trim()) {
            $txtName.Text = "$($parsed.type.ToUpper()) $($parsed.server):$($parsed.port)"
        }
        $lblMsg.ForeColor = $cGreen
        $lblMsg.Text = "已解析：$($parsed.type.ToUpperCase()) $($parsed.server):$($parsed.port)（确认无误后点「保存并生效」）"
    })

    $btnSave.Add_Click({
        $srv = $txtServer.Text.Trim()
        $prtText = $txtPort.Text.Trim()
        if (-not $srv) {
            $lblMsg.ForeColor = $cAmber; $lblMsg.Text = '请填写服务器 IP 或域名。'; return
        }
        $prt = 0
        if (-not [int]::TryParse($prtText, [ref]$prt) -or $prt -lt 1 -or $prt -gt 65535) {
            $lblMsg.ForeColor = $cAmber; $lblMsg.Text = '端口必须是 1–65535 之间的整数。'; return
        }

        $proto = [string]$cmbProto.SelectedItem
        $nm = $txtName.Text.Trim()
        if (-not $nm) { $nm = "$($proto.ToUpper()) $($srv):$prt" }
        $regionKey = $script:RegionKeys[[Math]::Max(0, $cmbRegion.SelectedIndex)]

        $payload = [ordered]@{
            type        = $proto
            name        = $nm
            server      = $srv
            port        = $prt
            username    = $txtUser.Text
            password    = $txtPass.Text
            udp         = $chkUdp.Checked
            autoFront   = $chkAutoFront.Checked
            setActive   = $chkSetActive.Checked
            frontRegion = $regionKey
        } | ConvertTo-Json -Compress

        $btnSave.Enabled = $false
        $btnSave.Text = '正在写入并重载...'
        $lblMsg.ForeColor = $cBlue
        $lblMsg.Text = '正在写入 Clash 并测速挂载前置，请稍候...'
        $dlg.Refresh()

        # Run via hidden process with stdin pipe (never exposes password on cmdline)
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $NodeExe
        $psi.Arguments = "`"$KeeperJs`" --add-proxy"
        $psi.WorkingDirectory = $ScriptDir
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $psi.RedirectStandardInput = $true
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
        $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8
        $proc = New-Object System.Diagnostics.Process
        $proc.StartInfo = $psi
        [void]$proc.Start()
        $bytes = (New-Object System.Text.UTF8Encoding($false)).GetBytes($payload)
        $proc.StandardInput.BaseStream.Write($bytes, 0, $bytes.Length)
        $proc.StandardInput.BaseStream.Flush()
        $proc.StandardInput.Close()
        $out = $proc.StandardOutput.ReadToEnd()
        $err = $proc.StandardError.ReadToEnd()
        $proc.WaitForExit()
        $proc.Dispose()

        $btnSave.Enabled = $true
        $btnSave.Text = '保存并生效'

        try {
            $res = $out | ConvertFrom-Json
            if ($res.ok) {
                $tip = "已添加：$($res.name)"
                if ($res.front) { $tip += "`r`n前置：$($res.front) ($($res.frontDelay)ms)" }
                if ($res.warning) { $tip += "`r`n`r`n提示：$($res.warning)" }
                else { $tip += "`r`n已写入订阅「编辑代理」文件，更新订阅不丢失。" }
                [System.Windows.Forms.MessageBox]::Show($tip, '添加成功', 'OK', 'Information') | Out-Null
                Trigger-LoadNodes
                Trigger-StatusCheck
                Update-LogView
                $dlg.Close()
            } else {
                $lblMsg.ForeColor = $cRed
                $lblMsg.Text = "添加失败：$($res.error)"
            }
        } catch {
            $lblMsg.ForeColor = $cRed
            $errShow = if ($err) { $err.Trim() } elseif ($out) { $out.Trim() } else { '未知错误' }
            $lblMsg.Text = "添加失败：$errShow"
        }
    })

    $dlg.Add_FormClosed({
        $script:State.DialogOpen = $false
        $dlg.Dispose()
    })
    [void]$dlg.ShowDialog($drawer)
}

# ── Edge-Snap & Drawer Positioning ─────────────────────────────────────────
function Get-WorkAreaFor($formObj) {
    return [System.Windows.Forms.Screen]::FromControl($formObj).WorkingArea
}

function Snap-PillToNearestEdge {
    $wa = Get-WorkAreaFor $pill
    $y = [Math]::Max($wa.Top + 10, [Math]::Min($wa.Bottom - $PILL_H - 10, $pill.Top))
    if (($pill.Left - $wa.Left) -le $script:Dock.SnapDist) {
        $script:Dock.Edge = 'left'
        $pill.Location = New-Object System.Drawing.Point($wa.Left, $y)
    } elseif (($wa.Right - $pill.Right) -le $script:Dock.SnapDist) {
        $script:Dock.Edge = 'right'
        $pill.Location = New-Object System.Drawing.Point(($wa.Right - $PILL_W), $y)
    } else {
        $script:Dock.Edge = 'none'
        $pill.Location = New-Object System.Drawing.Point($pill.Left, $y)
    }
    $script:Dock.Hidden = $false
    $pill.Invalidate()
    Save-UiState
}

function Get-DockedTargetX([bool]$hide) {
    $wa = Get-WorkAreaFor $pill
    if ($script:Dock.Edge -eq 'left') {
        if ($hide) { return ($wa.Left - $PILL_W + $script:Dock.PeekW) }
        return $wa.Left
    } elseif ($script:Dock.Edge -eq 'right') {
        if ($hide) { return ($wa.Right - $script:Dock.PeekW) }
        return ($wa.Right - $PILL_W)
    }
    return $pill.Left
}

function Animate-PillHidden([bool]$hide) {
    if ($script:Dock.Edge -eq 'none') { return }
    $script:Dock.Hidden = $hide
    $script:Dock.TargetX = Get-DockedTargetX $hide
    $script:Dock.Animating = $true
    $pill.Invalidate()
}

function Position-DrawerNearPill {
    $wa = Get-WorkAreaFor $pill
    $gap = 8
    $x = if ($script:Dock.Edge -eq 'left' -or $pill.Left -lt ($wa.Left + $wa.Width / 2)) {
        [Math]::Max($wa.Left + 8, $pill.Right + $gap)
    } else {
        [Math]::Min($wa.Right - $DRW_W - 8, $pill.Left - $DRW_W - $gap)
    }
    if ($x + $DRW_W -gt $wa.Right - 4) { $x = $wa.Right - $DRW_W - 8 }
    if ($x -lt $wa.Left + 4) { $x = $wa.Left + 8 }
    $y = [Math]::Max($wa.Top + 10, [Math]::Min($wa.Bottom - $DRW_H - 10, $pill.Top - 20))
    $drawer.Location = New-Object System.Drawing.Point($x, $y)
}

function Show-Drawer {
    if (-not $pill.Visible) { $pill.Show() }
    if ($script:Dock.Hidden) {
        $script:Dock.Hidden = $false
        $pill.Left = Get-DockedTargetX $false
        $script:Dock.Animating = $false
        $pill.Invalidate()
    }
    Position-DrawerNearPill
    $script:Dock.DrawerLeaveAt = [DateTime]::MinValue
    $drawer.Show()
    $drawer.BringToFront()
    Update-LogView
    if (-not $script:State.NodesLoaded) { Trigger-LoadNodes }
}

function Hide-Drawer {
    $script:Dock.DrawerLeaveAt = [DateTime]::MinValue
    $drawer.Hide()
}

# ── UI Refresh & Async Actions ─────────────────────────────────────────────

function Update-DaemonUi {
    $p = Get-KeeperProcess
    if ($p) {
        $script:State.Running = $true
        $script:State.Pid = $p.Id
        $btnToggle.Text = '■ 停止守护'
        $btnToggle.BackColor = $cRed
        $btnToggle.FlatAppearance.MouseOverBackColor = $cRedHi
        $miToggle.Text = '停止守护'
        $tray.Text = "出口前置守护 · 运行中 (PID $($p.Id))"
    } else {
        $script:State.Running = $false
        $script:State.Pid = 0
        $btnToggle.Text = '▶ 启动守护'
        $btnToggle.BackColor = $cGreen
        $btnToggle.FlatAppearance.MouseOverBackColor = $cGreenHi
        $miToggle.Text = '启动守护'
        $tray.Text = '出口前置守护 · 已停止'
    }
    $heroCard.Invalidate()
    $pill.Invalidate()
}

function Update-LogView {
    if (-not (Test-Path $LogFile)) { return }
    try {
        $info = Get-Item $LogFile
        if ($info.Length -eq $script:State.LastLogLen) { return }
        $script:State.LastLogLen = $info.Length
        $lines = Get-Content -Path $LogFile -Encoding UTF8 -Tail 30 -ErrorAction Stop
        $txtLog.Text = ($lines -join "`r`n")
        $txtLog.SelectionStart = $txtLog.Text.Length
        $txtLog.ScrollToCaret()
    } catch {}
}

function Trigger-LoadNodes {
    Run-AsyncAction $NodeExe "`"$KeeperJs`" --list-nodes" {
        param($out, $err)
        try {
            $j = $out | ConvertFrom-Json
            if ($j.exitGroup) { $script:State.ExitGroup = [string]$j.exitGroup }
            if ($j.nodes -and $j.nodes.Count -gt 0) {
                $curSel = if ($j.exitNode) { [string]$j.exitNode } else { $script:State.ExitNode }
                $script:State.CustomNodes.Clear()
                $cmbExit.BeginUpdate()
                $cmbExit.Items.Clear()
                $idx = 0; $matchIdx = 0
                foreach ($n in $j.nodes) {
                    $nm = [string]$n.name
                    if ($n.custom) { [void]$script:State.CustomNodes.Add($nm) }
                    [void]$cmbExit.Items.Add($nm)
                    if ($nm -eq $curSel) { $matchIdx = $idx }
                    $idx++
                }
                if ($cmbExit.Items.Count -gt 0) { $cmbExit.SelectedIndex = $matchIdx }
                $cmbExit.EndUpdate()
                $script:State.NodesLoaded = $true
            }
            if ($j.frontRegion) {
                $cmbRegion.SelectedIndex = Get-RegionIndex ([string]$j.frontRegion)
            }
        } catch {}
    }
}

function Trigger-StatusCheck {
    Run-AsyncAction $NodeExe "`"$KeeperJs`" --status" {
        param($out, $err)
        $line = ($out -split "`r?`n" | Where-Object { $_ -match '状态 \|' } | Select-Object -Last 1)
        if ($line) {
            if ($line -match '目标=([^|]+)') {
                $tgt = $Matches[1].Trim()
                $script:State.ExitNode = $tgt
                $script:State.ExitShort = (Get-ShortRegionTag $tgt '出口')
            }
            if ($line -match '出口组\(([^)]+)\)=([^|]+)') {
                $script:State.ExitGroup = $Matches[1].Trim()
                $ex = $Matches[2].Trim()
                $script:State.ExitLocked = ($ex -eq $script:State.ExitNode)
            }
            if ($line -match '地区=(\w+)') {
                $script:State.FrontRegion = $Matches[1].Trim()
            }
            if ($line -match '前置=直连机场') {
                $script:State.Chainable = $false
                $script:State.FrontShort = '直连'
                $script:State.FrontMs = '--'
            } elseif ($line -match '前置=(.+?)\s*\(([^)]+)ms\)') {
                $script:State.Chainable = $true
                $full = $Matches[1].Trim()
                $script:State.FrontFull = $full
                $script:State.FrontMs = $Matches[2].Trim()
                $script:State.FrontShort = Get-ShortFrontLabel $full $script:State.FrontRegion
            }
            if ($line -match '出口延迟=(\S+)') {
                $script:State.ExitMs = $Matches[1] -replace 'ms$', ''
            }
            if ($line -match 'TUN=([^|]+)') {
                $script:State.TunText = $Matches[1].Trim()
            }
            if ($script:State.ExitMs -eq 'TIMEOUT' -or ($script:State.Chainable -and $script:State.FrontMs -eq 'TIMEOUT') -or -not $script:State.ExitLocked) {
                $script:State.Health = 'warn'
            } elseif ($script:State.Running) {
                $script:State.Health = 'ok'
            } else {
                $script:State.Health = 'off'
            }
        } elseif ($err) {
            $script:State.Health = 'warn'
        }
        $heroCard.Invalidate()
        $pill.Invalidate()
        Update-LogView
    }
}

function Trigger-ApplyConfig {
    $newExit = [string]$cmbExit.SelectedItem
    if (-not $newExit) { return }
    $newRegion = $script:RegionKeys[[Math]::Max(0, $cmbRegion.SelectedIndex)]
    Save-KeeperConfig $newExit $script:State.ExitGroup $newRegion
    $script:State.ExitNode = $newExit
    $script:State.ExitShort = (Get-ShortRegionTag $newExit '出口')
    $script:State.FrontRegion = $newRegion
    $script:State.Health = 'busy'
    $pill.Invalidate(); $heroCard.Invalidate()
    Run-AsyncAction $NodeExe "`"$KeeperJs`" --apply-config" {
        param($out, $err)
        $script:State.Health = if ($script:State.Running) { 'ok' } else { 'off' }
        Update-LogView
        Trigger-StatusCheck
    }
}

function Trigger-DeleteProxy {
    $target = [string]$cmbExit.SelectedItem
    if (-not $target) { return }
    $isCustom = $script:State.CustomNodes.Contains($target)
    $srcTip = if ($isCustom) {
        '将同时从 Clash「编辑代理」扩展文件与当前配置中永久移除。'
    } else {
        '注意：该节点未出现在「编辑代理」prepend 列表中。若为机场订阅节点将被安全拦截；仅 SOCKS5/HTTP 落地节点会被移除。'
    }

    $script:State.DialogOpen = $true
    $ans = [System.Windows.Forms.MessageBox]::Show(
        $drawer,
        "确认删除节点「$target」？`r`n`r`n$srcTip",
        '删除节点确认',
        'YesNo',
        'Warning'
    )
    if ($ans -ne 'Yes') {
        $script:State.DialogOpen = $false
        $script:Dock.DrawerLeaveAt = [DateTime]::MinValue
        return
    }

    $payload = (@{ name = $target } | ConvertTo-Json -Compress)
    $script:State.Health = 'busy'
    $pill.Invalidate(); $heroCard.Invalidate()
    Run-AsyncAction $NodeExe "`"$KeeperJs`" --delete-proxy" -StdinText $payload -OnDone {
        param($out, $err)
        $script:State.Health = if ($script:State.Running) { 'ok' } else { 'off' }
        try {
            $res = $out | ConvertFrom-Json
            if ($res.ok) {
                $msg = "已删除：$($res.name)"
                if ($res.switchedTo) { $msg += "`r`n当前出口已自动切换为：$($res.switchedTo)" }
                if ($res.warning) { $msg += "`r`n`r`n提示：$($res.warning)" }
                [System.Windows.Forms.MessageBox]::Show($drawer, $msg, '删除成功', 'OK', 'Information') | Out-Null
            } else {
                [System.Windows.Forms.MessageBox]::Show($drawer, "删除失败：$($res.error)", '无法删除', 'OK', 'Warning') | Out-Null
            }
        } catch {
            $errShow = if ($err) { $err.Trim() } elseif ($out) { $out.Trim() } else { '未知错误' }
            [System.Windows.Forms.MessageBox]::Show($drawer, "删除失败：$errShow", '无法删除', 'OK', 'Error') | Out-Null
        }
        $script:State.DialogOpen = $false
        $script:Dock.DrawerLeaveAt = [DateTime]::MinValue
        Update-LogView
        Trigger-LoadNodes
        Trigger-StatusCheck
    }
}

function Trigger-Fastest {
    $script:State.Health = 'busy'
    $pill.Invalidate(); $heroCard.Invalidate()
    Run-AsyncAction $NodeExe "`"$KeeperJs`" --force-fastest" {
        param($out, $err)
        $script:State.Health = if ($script:State.Running) { 'ok' } else { 'off' }
        Update-LogView
        Trigger-StatusCheck
    }
}

function Trigger-IpCheck {
    $lblIp.Text = '实测出口 IP：查询中...'
    Run-AsyncAction 'curl.exe' '-sS --noproxy * -m 6 https://ipinfo.io/json' {
        param($out, $err)
        try {
            $j = $out | ConvertFrom-Json
            if ($j.ip) {
                $script:State.PublicIp = "$($j.ip) · $($j.city), $($j.country)"
            } elseif ($j.status -eq 429) {
                $script:State.PublicIp = 'ipinfo 限流 (429)，请稍后再查'
            } else {
                $script:State.PublicIp = '查询失败'
            }
        } catch {
            $script:State.PublicIp = '查询失败'
        }
        $lblIp.Text = "实测出口 IP：$($script:State.PublicIp)"
    }
}

# ── Drag + Click on Pill ───────────────────────────────────────────────────
$pill.Add_MouseDown({
    param($s, $e)
    if ($e.Button -ne 'Left') { return }
    $script:Dock.Dragging = $true
    $script:Dock.DragMoved = $false
    $script:Dock.Animating = $false
    $cur = [System.Windows.Forms.Cursor]::Position
    $script:Dock.DragOffX = $cur.X - $pill.Left
    $script:Dock.DragOffY = $cur.Y - $pill.Top
})

$pill.Add_MouseMove({
    param($s, $e)
    if (-not $script:Dock.Dragging) { return }
    $cur = [System.Windows.Forms.Cursor]::Position
    $nx = $cur.X - $script:Dock.DragOffX
    $ny = $cur.Y - $script:Dock.DragOffY
    if ([Math]::Abs($nx - $pill.Left) -gt 3 -or [Math]::Abs($ny - $pill.Top) -gt 3) {
        $script:Dock.DragMoved = $true
        $script:Dock.Hidden = $false
    }
    $pill.Location = New-Object System.Drawing.Point($nx, $ny)
    if ($drawer.Visible) { Position-DrawerNearPill }
})

$pill.Add_MouseUp({
    param($s, $e)
    if ($e.Button -eq 'Right') {
        $menu.Show([System.Windows.Forms.Cursor]::Position)
        return
    }
    if (-not $script:Dock.Dragging) { return }
    $script:Dock.Dragging = $false
    if ($script:Dock.DragMoved) {
        Snap-PillToNearestEdge
        if ($drawer.Visible) { Position-DrawerNearPill }
    } else {
        if ($drawer.Visible) { Hide-Drawer } else { Show-Drawer }
    }
})

$script:DrwDrag = $false
$script:DrwOff = New-Object System.Drawing.Point(0, 0)
$lblDTitle.Add_MouseDown({
    param($s, $e)
    if ($e.Button -eq 'Left') {
        $script:DrwDrag = $true
        $cur = [System.Windows.Forms.Cursor]::Position
        $script:DrwOff = New-Object System.Drawing.Point(($cur.X - $drawer.Left), ($cur.Y - $drawer.Top))
    }
})
$lblDTitle.Add_MouseMove({
    if ($script:DrwDrag) {
        $cur = [System.Windows.Forms.Cursor]::Position
        $drawer.Location = New-Object System.Drawing.Point(($cur.X - $script:DrwOff.X), ($cur.Y - $script:DrwOff.Y))
    }
})
$lblDTitle.Add_MouseUp({ $script:DrwDrag = $false })

# ── Button & Menu Events ───────────────────────────────────────────────────
$btnApply.Add_Click({ Trigger-ApplyConfig })
$btnAdd.Add_Click({ Show-AddProxyDialog })
$btnDelete.Add_Click({ Trigger-DeleteProxy })
$btnToggle.Add_Click({
    if (Get-KeeperProcess) { Stop-KeeperDaemon } else { [void](Start-KeeperDaemon) }
    Start-Sleep -Milliseconds 250
    Update-DaemonUi
    Trigger-StatusCheck
})
$btnFastest.Add_Click({ Trigger-Fastest })
$btnRefresh.Add_Click({ Trigger-LoadNodes; Trigger-StatusCheck })
$btnIp.Add_Click({ Trigger-IpCheck })

$btnFold.Add_Click({ Hide-Drawer })

$script:ReallyExit = $false
$miShow.Add_Click({ $pill.Show(); Show-Drawer })
$miAdd.Add_Click({ $pill.Show(); Show-Drawer; Show-AddProxyDialog })
$miToggle.Add_Click({ $btnToggle.PerformClick() })
$miFastest.Add_Click({ Trigger-Fastest })
$miReset.Add_Click({
    $wa = [System.Windows.Forms.Screen]::PrimaryScreen.WorkingArea
    $script:Dock.Edge = 'right'
    $script:Dock.Hidden = $false
    $script:Dock.Animating = $false
    $pill.Location = New-Object System.Drawing.Point(($wa.Right - $PILL_W), ($wa.Top + 140))
    $pill.Show()
    $pill.Invalidate()
    Save-UiState
})
$miExit.Add_Click({
    $script:ReallyExit = $true
    $drawer.Close()
    $pill.Close()
})
$tray.Add_DoubleClick({ $pill.Show(); Show-Drawer })

# ── Animation + Async Queue + Refresh Timer (30ms) ─────────────────────────
$script:Tick = 0
$animTimer = New-Object System.Windows.Forms.Timer
$animTimer.Interval = 30
$animTimer.Add_Tick({
    # 1) Smooth horizontal slide animation
    if ($script:Dock.Animating -and -not $script:Dock.Dragging) {
        $diff = $script:Dock.TargetX - $pill.Left
        if ([Math]::Abs($diff) -le 2) {
            $pill.Left = $script:Dock.TargetX
            $script:Dock.Animating = $false
        } else {
            $step = [int][Math]::Ceiling([Math]::Abs($diff) * 0.28)
            $pill.Left += $(if ($diff -gt 0) { $step } else { -$step })
        }
    }

    # 2) Auto-fold drawer after 5s idle + edge hover auto-expand/auto-hide for pill
    $cur = [System.Windows.Forms.Cursor]::Position
    $inPill = $pill.Visible -and $pill.Bounds.Contains($cur)
    $inDrawer = $drawer.Visible -and $drawer.Bounds.Contains($cur)
    $dropOpen = $script:State.DialogOpen -or ($drawer.Visible -and ($cmbExit.DroppedDown -or $cmbRegion.DroppedDown))

    if ($drawer.Visible) {
        if ($inDrawer -or $inPill -or $dropOpen -or $script:DrwDrag) {
            $script:Dock.DrawerLeaveAt = [DateTime]::MinValue
        } else {
            if ($script:Dock.DrawerLeaveAt -eq [DateTime]::MinValue) {
                $script:Dock.DrawerLeaveAt = [DateTime]::Now
            } elseif (([DateTime]::Now - $script:Dock.DrawerLeaveAt).TotalMilliseconds -ge 5000) {
                Hide-Drawer
                $script:Dock.LeaveAt = [DateTime]::Now
            }
        }
    }

    if ($pill.Visible -and -not $script:Dock.Dragging -and $script:Dock.Edge -ne 'none') {
        if ($inPill -or $inDrawer) {
            $script:Dock.LeaveAt = [DateTime]::MinValue
            if ($script:Dock.Hidden) { Animate-PillHidden $false }
        } else {
            if (-not $dropOpen -and -not $script:Dock.Hidden -and -not $drawer.Visible) {
                if ($script:Dock.LeaveAt -eq [DateTime]::MinValue) {
                    $script:Dock.LeaveAt = [DateTime]::Now
                } elseif (([DateTime]::Now - $script:Dock.LeaveAt).TotalMilliseconds -gt 2200) {
                    Animate-PillHidden $true
                }
            }
        }
    }

    # 3) Async command completion + queue pump
    if ($script:ActiveJob -ne $null -and $script:ActiveJob.Proc.HasExited) {
        $job = $script:ActiveJob
        $script:ActiveJob = $null
        $out = ''; $err = ''
        try { $out = $job.OutTask.GetAwaiter().GetResult() } catch {}
        try { $err = $job.ErrTask.GetAwaiter().GetResult() } catch {}
        $job.Proc.Dispose()
        & $job.OnDone $out $err
    }
    Pump-AsyncQueue

    # 4) Periodic refresh
    $script:Tick++
    if ($script:Tick % 65 -eq 0) {
        Update-DaemonUi
        if ($drawer.Visible) { Update-LogView }
    }
    if ($script:Tick % 330 -eq 0) {
        Trigger-StatusCheck
    }
})

$pill.Add_Shown({
    Update-DaemonUi
    Update-LogView
    Trigger-LoadNodes
    Trigger-StatusCheck
    $animTimer.Start()
})

$drawer.Add_FormClosing({
    param($s, $e)
    if (-not $script:ReallyExit -and $e.CloseReason -eq 'UserClosing') {
        $e.Cancel = $true
        $drawer.Hide()
    }
})

[void][System.Windows.Forms.Application]::Run($pill)
$animTimer.Stop()
$tray.Visible = $false
$tray.Dispose()
$tt.Dispose()
if (-not $drawer.IsDisposed) { $drawer.Dispose() }
$mutex.ReleaseMutex()
$mutex.Dispose()

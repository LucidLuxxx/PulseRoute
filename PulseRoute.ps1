<#
    PulseRoute.ps1
    ------------------
    A PingPlotter-style network diagnostic mini-app, PulseRoute, built with WinForms.

    - Enter a hostname or IP and click Start.
    - It traces the route (like tracert) to discover each hop.
    - It then continuously pings every hop in parallel, plotting a
      scrolling, color-coded latency graph and a live stats grid
      (Loss %, Sent, Recv, Current, Avg, Min, Max, Jitter).

    Run it with:
        powershell -ExecutionPolicy Bypass -File .\PulseRoute.ps1

    Requires Windows PowerShell / PowerShell on Windows (uses WinForms).
#>

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

# ---------------------------------------------------------------------------
# Shared state
# ---------------------------------------------------------------------------
$Global:MaxHops        = 30
$Global:HistoryLength  = 120     # samples kept per hop for the graph
$Global:PingTimeoutMs  = 1000
$Global:Hops           = @()     # array of hop objects (see Discover-Route)
$Global:TargetHost     = ""

$Global:PingCyclePS     = $null  # in-flight [powershell] instance for the current ping cycle
$Global:PingCycleHandle = $null  # its IAsyncResult

# NOTE: This runs inside its own PowerShell/runspace (background thread with
# no WinForms SynchronizationContext), so SendPingAsync + WaitAll here is
# safe and won't deadlock the UI. It must be self-contained: no calls to
# outer functions, no reliance on outer $Global: variables.
$Global:PingCycleScriptText = @'
param($HopList, $TimeoutMs)

$entries = @{}
foreach ($h in $HopList) {
    $p = New-Object System.Net.NetworkInformation.Ping
    $entries[$h.Number] = @{ Pinger = $p; Task = $p.SendPingAsync($h.Address, $TimeoutMs) }
}

$taskArray = @($entries.Values | ForEach-Object { $_.Task })
if ($taskArray.Count -gt 0) {
    try {
        [System.Threading.Tasks.Task]::WaitAll([System.Threading.Tasks.Task[]]$taskArray, $TimeoutMs + 1000) | Out-Null
    } catch { }
}

$results = @()
foreach ($h in $HopList) {
    $entry = $entries[$h.Number]
    $task = $entry.Task
    $success = $false
    $rtt = -1
    if ($task.IsCompleted -and -not $task.IsFaulted) {
        $reply = $task.Result
        if ($reply.Status -eq [System.Net.NetworkInformation.IPStatus]::Success) {
            $success = $true
            $rtt = $reply.RoundtripTime
        }
    }
    $entry.Pinger.Dispose()
    $results += [PSCustomObject]@{ Number = $h.Number; Success = $success; Rtt = $rtt }
}
return $results
'@

$Global:Palette = @(
    [System.Drawing.Color]::FromArgb(231,76,60),
    [System.Drawing.Color]::FromArgb(41,128,185),
    [System.Drawing.Color]::FromArgb(39,174,96),
    [System.Drawing.Color]::FromArgb(241,196,15),
    [System.Drawing.Color]::FromArgb(155,89,182),
    [System.Drawing.Color]::FromArgb(26,188,156),
    [System.Drawing.Color]::FromArgb(230,126,34),
    [System.Drawing.Color]::FromArgb(52,73,94),
    [System.Drawing.Color]::FromArgb(211,84,0),
    [System.Drawing.Color]::FromArgb(142,68,173)
)

# ---------------------------------------------------------------------------
# Route discovery (TTL-based, like tracert)
# ---------------------------------------------------------------------------
# NOTE: This runs inside its own PowerShell/runspace via [powershell]::Create()
# + BeginInvoke(), so it must be self-contained (no calls to outer functions,
# no reliance on outer $Global: variables - everything is passed as args).
$Global:DiscoverScriptText = @'
param($TargetHostName, $MaxHops, $TimeoutMs)

$results = @()
$pingSender = New-Object System.Net.NetworkInformation.Ping
$buffer = [System.Text.Encoding]::ASCII.GetBytes("PulseRoute-probe")

for ($ttl = 1; $ttl -le $MaxHops; $ttl++) {
    $options = New-Object System.Net.NetworkInformation.PingOptions($ttl, $true)
    $reply = $null
    try {
        $reply = $pingSender.Send($TargetHostName, $TimeoutMs, $buffer, $options)
    } catch {
        $results += [PSCustomObject]@{ Number = $ttl; Address = "*"; Hostname = "Request failed" }
        continue
    }

    if ($reply.Status -eq [System.Net.NetworkInformation.IPStatus]::TtlExpired -or
        $reply.Status -eq [System.Net.NetworkInformation.IPStatus]::Success) {

        $addr = $reply.Address.ToString()
        $hostname = $addr
        try {
            $entry = [System.Net.Dns]::GetHostEntry($addr)
            if ($entry -and $entry.HostName) { $hostname = $entry.HostName }
        } catch { }

        $results += [PSCustomObject]@{ Number = $ttl; Address = $addr; Hostname = $hostname }

        if ($reply.Status -eq [System.Net.NetworkInformation.IPStatus]::Success) { break }
    }
    else {
        $results += [PSCustomObject]@{ Number = $ttl; Address = "*"; Hostname = "Request timed out" }
    }
}
$pingSender.Dispose()
return $results
'@

# ---------------------------------------------------------------------------
# Form / controls
# ---------------------------------------------------------------------------
$form = New-Object System.Windows.Forms.Form
$form.Text = "PulseRoute"
$form.Size = New-Object System.Drawing.Size(1120, 780)
$form.MinimumSize = New-Object System.Drawing.Size(880, 600)
$form.StartPosition = "CenterScreen"
$form.Font = New-Object System.Drawing.Font("Segoe UI", 9)

$Global:UseDarkMode = $true

$lblTarget = New-Object System.Windows.Forms.Label
$lblTarget.Text = "Target host/IP:"
$lblTarget.Location = New-Object System.Drawing.Point(12, 16)
$lblTarget.AutoSize = $true

$txtTarget = New-Object System.Windows.Forms.TextBox
$txtTarget.Location = New-Object System.Drawing.Point(110, 12)
$txtTarget.Size = New-Object System.Drawing.Size(260, 22)
$txtTarget.Text = "google.com"

$btnStart = New-Object System.Windows.Forms.Button
$btnStart.Text = "Start"
$btnStart.Location = New-Object System.Drawing.Point(382, 10)
$btnStart.Size = New-Object System.Drawing.Size(80, 26)

$btnStop = New-Object System.Windows.Forms.Button
$btnStop.Text = "Stop"
$btnStop.Location = New-Object System.Drawing.Point(468, 10)
$btnStop.Size = New-Object System.Drawing.Size(80, 26)
$btnStop.Enabled = $false

$lblStatus = New-Object System.Windows.Forms.Label
$lblStatus.Text = "Idle"
$lblStatus.Location = New-Object System.Drawing.Point(562, 16)
$lblStatus.AutoSize = $true
$lblStatus.ForeColor = [System.Drawing.Color]::DimGray

$chkDarkMode = New-Object System.Windows.Forms.CheckBox
$chkDarkMode.Text = "Dark mode"
$chkDarkMode.Location = New-Object System.Drawing.Point(650, 14)
$chkDarkMode.AutoSize = $true
$chkDarkMode.Checked = $true

$grid = New-Object System.Windows.Forms.DataGridView
$grid.Dock = [System.Windows.Forms.DockStyle]::Fill
$grid.ReadOnly = $true
$grid.AllowUserToAddRows = $false
$grid.AllowUserToDeleteRows = $false
$grid.AllowUserToResizeRows = $false
$grid.RowHeadersVisible = $false
$grid.AutoSizeColumnsMode = [System.Windows.Forms.DataGridViewAutoSizeColumnsMode]::Fill
$grid.SelectionMode = [System.Windows.Forms.DataGridViewSelectionMode]::FullRowSelect
$grid.BackgroundColor = [System.Drawing.Color]::White
$grid.EditMode = [System.Windows.Forms.DataGridViewEditMode]::EditProgrammatically
$grid.BorderStyle = [System.Windows.Forms.BorderStyle]::Fixed3D
$grid.EnableHeadersVisualStyles = $true

[void]$grid.Columns.Add("Hop", "Hop")
[void]$grid.Columns.Add("Address", "Address / Hostname")
[void]$grid.Columns.Add("Loss", "Loss %")
[void]$grid.Columns.Add("Sent", "Sent")
[void]$grid.Columns.Add("Recv", "Recv")
[void]$grid.Columns.Add("Cur", "Current (ms)")
[void]$grid.Columns.Add("Avg", "Avg (ms)")
[void]$grid.Columns.Add("Min", "Min (ms)")
[void]$grid.Columns.Add("Max", "Max (ms)")
[void]$grid.Columns.Add("Jitter", "Jitter (ms)")
$grid.Columns["Address"].FillWeight = 220
$grid.Columns["Hop"].FillWeight = 45

$lblGraph = New-Object System.Windows.Forms.Label
$lblGraph.Text = "Latency by hop (each color = one hop; matches the 'Hop' column in the grid above)"
$lblGraph.AutoSize = $true
$lblGraph.ForeColor = [System.Drawing.Color]::DimGray
$lblGraph.Margin = New-Object System.Windows.Forms.Padding(0, 8, 0, 8)

$graphPanel = New-Object System.Windows.Forms.Panel
$graphPanel.Dock = [System.Windows.Forms.DockStyle]::Fill
$graphPanel.BackColor = [System.Drawing.Color]::White

$graphHostPanel = New-Object System.Windows.Forms.Panel
$graphHostPanel.Dock = [System.Windows.Forms.DockStyle]::Fill
$graphHostPanel.Padding = New-Object System.Windows.Forms.Padding(0)
$graphHostPanel.Controls.Add($graphPanel)
$graphHostPanel.Controls.Add($lblGraph)
$lblGraph.Dock = [System.Windows.Forms.DockStyle]::Top
$graphPanel.Dock = [System.Windows.Forms.DockStyle]::Fill

$mainLayout = New-Object System.Windows.Forms.Panel
$mainLayout.Location = New-Object System.Drawing.Point(12, 46)
$mainLayout.Size = New-Object System.Drawing.Size(1080, 690)
$mainLayout.Anchor = [System.Windows.Forms.AnchorStyles]::Top -bor [System.Windows.Forms.AnchorStyles]::Bottom -bor [System.Windows.Forms.AnchorStyles]::Left -bor [System.Windows.Forms.AnchorStyles]::Right
$mainLayout.Padding = New-Object System.Windows.Forms.Padding(0)

$splitter = New-Object System.Windows.Forms.SplitContainer
$splitter.Dock = [System.Windows.Forms.DockStyle]::Fill
$splitter.Orientation = [System.Windows.Forms.Orientation]::Horizontal
$splitter.SplitterDistance = 320
$splitter.FixedPanel = [System.Windows.Forms.FixedPanel]::None
$splitter.Panel1.Padding = New-Object System.Windows.Forms.Padding(0)
$splitter.Panel2.Padding = New-Object System.Windows.Forms.Padding(0)
$splitter.Panel1.Controls.Add($grid)
$splitter.Panel2.Controls.Add($graphHostPanel)

$mainLayout.Controls.Add($splitter)

$form.Add_Shown({
    $splitter.Panel1MinSize = 180
    $splitter.Panel2MinSize = 180
    $splitter.SplitterDistance = [Math]::Min(320, [Math]::Max(180, [int]($splitter.Height * 0.45)))
})

function Set-Theme {
    if ($Global:UseDarkMode) {
        $form.BackColor = [System.Drawing.Color]::FromArgb(24, 24, 24)
        $form.ForeColor = [System.Drawing.Color]::FromArgb(240, 240, 240)
        $lblTarget.ForeColor = [System.Drawing.Color]::FromArgb(240, 240, 240)
        $lblStatus.ForeColor = [System.Drawing.Color]::FromArgb(220, 220, 220)
        $lblGraph.ForeColor = [System.Drawing.Color]::FromArgb(220, 220, 220)
        $chkDarkMode.ForeColor = [System.Drawing.Color]::FromArgb(240, 240, 240)

        $txtTarget.BackColor = [System.Drawing.Color]::FromArgb(40, 40, 40)
        $txtTarget.ForeColor = [System.Drawing.Color]::FromArgb(240, 240, 240)
        $txtTarget.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle

        $btnStart.BackColor = [System.Drawing.Color]::FromArgb(52, 58, 64)
        $btnStop.BackColor = [System.Drawing.Color]::FromArgb(52, 58, 64)
        $btnStart.ForeColor = [System.Drawing.Color]::FromArgb(240, 240, 240)
        $btnStop.ForeColor = [System.Drawing.Color]::FromArgb(240, 240, 240)

        $graphPanel.BackColor = [System.Drawing.Color]::FromArgb(28, 28, 28)
        $graphHostPanel.BackColor = [System.Drawing.Color]::FromArgb(24, 24, 24)
        $mainLayout.BackColor = [System.Drawing.Color]::FromArgb(24, 24, 24)
        $splitter.BackColor = [System.Drawing.Color]::FromArgb(24, 24, 24)

        $grid.BackgroundColor = [System.Drawing.Color]::FromArgb(34, 34, 34)
        $grid.DefaultCellStyle.BackColor = [System.Drawing.Color]::FromArgb(34, 34, 34)
        $grid.DefaultCellStyle.ForeColor = [System.Drawing.Color]::FromArgb(240, 240, 240)
        $grid.DefaultCellStyle.SelectionBackColor = [System.Drawing.Color]::FromArgb(70, 130, 180)
        $grid.DefaultCellStyle.SelectionForeColor = [System.Drawing.Color]::White
        $grid.AlternatingRowsDefaultCellStyle.BackColor = [System.Drawing.Color]::FromArgb(30, 30, 30)
        $grid.AlternatingRowsDefaultCellStyle.ForeColor = [System.Drawing.Color]::FromArgb(240, 240, 240)
        $grid.ColumnHeadersDefaultCellStyle.BackColor = [System.Drawing.Color]::FromArgb(44, 44, 44)
        $grid.ColumnHeadersDefaultCellStyle.ForeColor = [System.Drawing.Color]::FromArgb(240, 240, 240)
        $grid.RowsDefaultCellStyle.BackColor = [System.Drawing.Color]::FromArgb(34, 34, 34)
        $grid.RowsDefaultCellStyle.ForeColor = [System.Drawing.Color]::FromArgb(240, 240, 240)
        $grid.EnableHeadersVisualStyles = $false
    }
    else {
        $form.BackColor = [System.Drawing.Color]::White
        $form.ForeColor = [System.Drawing.Color]::FromArgb(42, 42, 42)
        $lblTarget.ForeColor = [System.Drawing.Color]::FromArgb(42, 42, 42)
        $lblStatus.ForeColor = [System.Drawing.Color]::DimGray
        $lblGraph.ForeColor = [System.Drawing.Color]::DimGray
        $chkDarkMode.ForeColor = [System.Drawing.Color]::FromArgb(42, 42, 42)

        $txtTarget.BackColor = [System.Drawing.Color]::White
        $txtTarget.ForeColor = [System.Drawing.Color]::Black
        $txtTarget.BorderStyle = [System.Windows.Forms.BorderStyle]::Fixed3D

        $btnStart.BackColor = [System.Drawing.SystemColors]::Control
        $btnStop.BackColor = [System.Drawing.SystemColors]::Control
        $btnStart.ForeColor = [System.Drawing.Color]::Black
        $btnStop.ForeColor = [System.Drawing.Color]::Black

        $graphPanel.BackColor = [System.Drawing.Color]::White
        $graphHostPanel.BackColor = [System.Drawing.Color]::White
        $mainLayout.BackColor = [System.Drawing.Color]::White
        $splitter.BackColor = [System.Drawing.Color]::White

        $grid.BackgroundColor = [System.Drawing.Color]::White
        $grid.DefaultCellStyle.BackColor = [System.Drawing.Color]::White
        $grid.DefaultCellStyle.ForeColor = [System.Drawing.Color]::Black
        $grid.DefaultCellStyle.SelectionBackColor = [System.Drawing.SystemColors]::Highlight
        $grid.DefaultCellStyle.SelectionForeColor = [System.Drawing.Color]::White
        $grid.AlternatingRowsDefaultCellStyle.BackColor = [System.Drawing.Color]::FromArgb(248, 248, 248)
        $grid.AlternatingRowsDefaultCellStyle.ForeColor = [System.Drawing.Color]::Black
        $grid.ColumnHeadersDefaultCellStyle.BackColor = [System.Drawing.SystemColors]::Control
        $grid.ColumnHeadersDefaultCellStyle.ForeColor = [System.Drawing.Color]::Black
        $grid.RowsDefaultCellStyle.BackColor = [System.Drawing.Color]::White
        $grid.RowsDefaultCellStyle.ForeColor = [System.Drawing.Color]::Black
        $grid.EnableHeadersVisualStyles = $true
    }

    $graphPanel.Invalidate()
    $grid.Invalidate()
}

$chkDarkMode.Add_CheckedChanged({
    $Global:UseDarkMode = $chkDarkMode.Checked
    Set-Theme
})

$form.Controls.AddRange(@($lblTarget, $txtTarget, $btnStart, $btnStop, $lblStatus, $chkDarkMode, $mainLayout))
Set-Theme

# ---------------------------------------------------------------------------
# Grid + graph refresh
# ---------------------------------------------------------------------------
function Update-Grid {
    for ($i = 0; $i -lt $Global:Hops.Count; $i++) {
        $hop = $Global:Hops[$i]
        $row = $grid.Rows[$i]

        if ($hop.Address -eq "*") {
            $row.Cells["Loss"].Value = "100%"
            $row.Cells["Cur"].Value = "*"
            continue
        }

        $validSamples = @($hop.History | Where-Object { $_ -ge 0 })
        $sent = $hop.Sent
        $recv = $hop.Recv
        $loss = if ($sent -gt 0) { [Math]::Round((($sent - $recv) / $sent) * 100, 1) } else { 0 }
        $cur = if ($hop.History.Count -gt 0) { $hop.History[$hop.History.Count - 1] } else { -1 }

        $avg = 0; $min = 0; $max = 0; $jitter = 0
        if ($validSamples.Count -gt 0) {
            $avg = [Math]::Round(($validSamples | Measure-Object -Average).Average, 1)
            $min = [Math]::Round(($validSamples | Measure-Object -Minimum).Minimum, 1)
            $max = [Math]::Round(($validSamples | Measure-Object -Maximum).Maximum, 1)
        }
        if ($validSamples.Count -ge 2) {
            $diffs = @()
            for ($k = 1; $k -lt $validSamples.Count; $k++) {
                $diffs += [Math]::Abs($validSamples[$k] - $validSamples[$k - 1])
            }
            $jitter = [Math]::Round(($diffs | Measure-Object -Average).Average, 1)
        }

        $row.Cells["Loss"].Value = "$loss%"
        $row.Cells["Sent"].Value = $sent
        $row.Cells["Recv"].Value = $recv
        $row.Cells["Cur"].Value = if ($cur -ge 0) { $cur } else { "*" }
        $row.Cells["Avg"].Value = $avg
        $row.Cells["Min"].Value = $min
        $row.Cells["Max"].Value = $max
        $row.Cells["Jitter"].Value = $jitter
    }
}

function Update-PingResults {
    param($Results)

    if (-not $Results) { return }

    $byNumber = @{}
    foreach ($r in $Results) { $byNumber[$r.Number] = $r }

    foreach ($hop in $Global:Hops) {
        if ($hop.Address -eq "*") { continue }
        if (-not $byNumber.ContainsKey($hop.Number)) { continue }

        $r = $byNumber[$hop.Number]
        $hop.Sent = $hop.Sent + 1
        $rtt = -1
        if ($r.Success) {
            $rtt = $r.Rtt
            $hop.Recv = $hop.Recv + 1
        }

        [void]$hop.History.Add([double]$rtt)
        if ($hop.History.Count -gt $Global:HistoryLength) { $hop.History.RemoveAt(0) }
    }

    Update-Grid
    $graphPanel.Invalidate()
}

# ---------------------------------------------------------------------------
# Graph rendering
# ---------------------------------------------------------------------------
$graphPanel.Add_Paint({
    $paintEvent = $args[1]
    $g = $paintEvent.Graphics
    $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias

    $w = $graphPanel.ClientSize.Width
    $h = $graphPanel.ClientSize.Height
    $marginL = 55; $marginB = 25; $marginT = 12; $marginR = 15
    $plotW = $w - $marginL - $marginR
    $plotH = $h - $marginT - $marginB
    if ($plotW -le 10 -or $plotH -le 10) { return }

    $bgColor = if ($Global:UseDarkMode) { [System.Drawing.Color]::FromArgb(28, 28, 28) } else { [System.Drawing.Color]::White }
    $g.FillRectangle((New-Object System.Drawing.SolidBrush($bgColor)), 0, 0, $w, $h)

    # Determine y-axis scale from current data
    $maxLatency = 50.0
    foreach ($hop in $Global:Hops) {
        foreach ($v in $hop.History) { if ($v -gt $maxLatency) { $maxLatency = $v } }
    }
    $maxLatency = [Math]::Ceiling(($maxLatency * 1.15) / 10.0) * 10.0

    $gridColor = if ($Global:UseDarkMode) { [System.Drawing.Color]::FromArgb(70, 70, 70) } else { [System.Drawing.Color]::FromArgb(230, 230, 230) }
    $axisColor = if ($Global:UseDarkMode) { [System.Drawing.Color]::FromArgb(160, 160, 160) } else { [System.Drawing.Color]::FromArgb(120, 120, 120) }
    $textColor = if ($Global:UseDarkMode) { [System.Drawing.Color]::FromArgb(220, 220, 220) } else { [System.Drawing.Color]::DimGray }

    $gridPen = New-Object System.Drawing.Pen($gridColor)
    $axisPen = New-Object System.Drawing.Pen($axisColor)
    $font = New-Object System.Drawing.Font("Segoe UI", 8)
    $textBrush = New-Object System.Drawing.SolidBrush($textColor)

    $steps = 5
    for ($i = 0; $i -le $steps; $i++) {
        $y = $marginT + $plotH - ($plotH * $i / $steps)
        $g.DrawLine($gridPen, $marginL, $y, ($marginL + $plotW), $y)
        $val = [Math]::Round($maxLatency * $i / $steps)
        $g.DrawString("$val ms", $font, $textBrush, 2, ($y - 7))
    }

    $g.DrawLine($axisPen, $marginL, $marginT, $marginL, ($marginT + $plotH))
    $g.DrawLine($axisPen, $marginL, ($marginT + $plotH), ($marginL + $plotW), ($marginT + $plotH))

    $idx = 0
    foreach ($hop in $Global:Hops) {
        if ($hop.Address -eq "*") { $idx++; continue }

        $color = $Global:Palette[$idx % $Global:Palette.Count]
        $pen = New-Object System.Drawing.Pen($color, 1.7)

        $count = $hop.History.Count
        if ($count -ge 2) {
            $points = New-Object System.Collections.Generic.List[System.Drawing.PointF]
            for ($j = 0; $j -lt $count; $j++) {
                $v = $hop.History[$j]
                if ($v -lt 0) { continue }
                $x = $marginL + ($plotW * $j / [Math]::Max(1, ($Global:HistoryLength - 1)))
                $y = $marginT + $plotH - ($plotH * $v / $maxLatency)
                $points.Add((New-Object System.Drawing.PointF($x, $y)))
            }
            if ($points.Count -ge 2) { $g.DrawLines($pen, $points.ToArray()) }
        }
        $pen.Dispose()
        $idx++
    }

    $gridPen.Dispose(); $axisPen.Dispose(); $font.Dispose(); $textBrush.Dispose()
})

# ---------------------------------------------------------------------------
# Timer for continuous pinging
# ---------------------------------------------------------------------------
$Global:Timer = New-Object System.Windows.Forms.Timer
$Global:Timer.Interval = 1000
$Global:Timer.Add_Tick({
    # If a ping cycle is already running, check whether it's done this tick.
    if ($Global:PingCycleHandle) {
        if (-not $Global:PingCycleHandle.IsCompleted) { return }  # still running, wait for next tick

        try {
            $results = $Global:PingCyclePS.EndInvoke($Global:PingCycleHandle)
            if (-not $Global:PingCyclePS.HadErrors) {
                Update-PingResults -Results $results
            }
        } catch { }
        finally {
            $Global:PingCyclePS.Dispose()
            $Global:PingCyclePS = $null
            $Global:PingCycleHandle = $null
        }
    }

    if (-not $Global:Hops -or $Global:Hops.Count -eq 0) { return }

    $activeHops = @($Global:Hops | Where-Object { $_.Address -ne "*" } | ForEach-Object {
        [PSCustomObject]@{ Number = $_.Number; Address = $_.Address }
    })
    if ($activeHops.Count -eq 0) { return }

    $Global:PingCyclePS = [powershell]::Create()
    [void]$Global:PingCyclePS.AddScript($Global:PingCycleScriptText).
        AddArgument($activeHops).
        AddArgument($Global:PingTimeoutMs)
    $Global:PingCycleHandle = $Global:PingCyclePS.BeginInvoke()
})

# ---------------------------------------------------------------------------
# Background route discovery so the UI doesn't freeze
#
# WinForms' BackgroundWorker runs DoWork on a bare .NET threadpool thread,
# which has no PowerShell runspace attached - calling PS functions there
# throws "There is no Runspace available to run scripts in this thread."
# Instead we use a dedicated [powershell] instance (which creates and owns
# its own runspace) invoked asynchronously via BeginInvoke(), and poll for
# completion with a small WinForms Timer (safe on the UI thread).
# ---------------------------------------------------------------------------
$Global:DiscoveryPS     = $null
$Global:DiscoveryHandle = $null

$Global:DiscoveryTimer = New-Object System.Windows.Forms.Timer
$Global:DiscoveryTimer.Interval = 150

function Initialize-HopState {
    param($RouteResult)

    if (-not $RouteResult -or $RouteResult.Count -eq 0) {
        [System.Windows.Forms.MessageBox]::Show("Could not resolve or reach the target.", "No route found") | Out-Null
        $lblStatus.Text = "No route found"
        $lblStatus.ForeColor = [System.Drawing.Color]::Firebrick
        $btnStart.Enabled = $true
        return
    }

    $grid.Rows.Clear()
    $Global:Hops = @()
    $i = 0
    foreach ($h in $RouteResult) {
        $color = $Global:Palette[$i % $Global:Palette.Count]
        $label = if ($h.Hostname -ne $h.Address) { "$($h.Hostname) [$($h.Address)]" } else { $h.Address }
        $rowIndex = $grid.Rows.Add($h.Number, $label, "0%", 0, 0, "-", "-", "-", "-", "-")
        $grid.Rows[$rowIndex].Cells["Hop"].Style.BackColor = $color
        $grid.Rows[$rowIndex].Cells["Hop"].Style.ForeColor = [System.Drawing.Color]::White
        $grid.Rows[$rowIndex].Cells["Hop"].Style.Font = New-Object System.Drawing.Font("Segoe UI", 9, [System.Drawing.FontStyle]::Bold)

        $hopObj = [PSCustomObject]@{
            Number   = $h.Number
            Address  = $h.Address
            Hostname = $h.Hostname
            Sent     = 0
            Recv     = 0
            History  = New-Object System.Collections.Generic.List[double]
        }
        $Global:Hops += $hopObj
        $i++
    }

    $lblStatus.Text = "Monitoring $($Global:TargetHost) - $($Global:Hops.Count) hops"
    $lblStatus.ForeColor = [System.Drawing.Color]::SeaGreen
    $btnStop.Enabled = $true
    $btnStart.Enabled = $true
    $graphPanel.Invalidate()
    $Global:Timer.Start()
}

$Global:DiscoveryTimer.Add_Tick({
    if (-not $Global:DiscoveryHandle -or -not $Global:DiscoveryHandle.IsCompleted) { return }

    $Global:DiscoveryTimer.Stop()
    try {
        $routeResult = $Global:DiscoveryPS.EndInvoke($Global:DiscoveryHandle)

        if ($Global:DiscoveryPS.HadErrors) {
            $errText = ($Global:DiscoveryPS.Streams.Error | Out-String).Trim()
            [System.Windows.Forms.MessageBox]::Show("Error discovering route: $errText", "Error") | Out-Null
            $lblStatus.Text = "Error"
            $lblStatus.ForeColor = [System.Drawing.Color]::Firebrick
            $btnStart.Enabled = $true
        }
        else {
            Initialize-HopState -RouteResult $routeResult
        }
    }
    catch {
        [System.Windows.Forms.MessageBox]::Show("Error discovering route: $($_.Exception.Message)", "Error") | Out-Null
        $lblStatus.Text = "Error"
        $lblStatus.ForeColor = [System.Drawing.Color]::Firebrick
        $btnStart.Enabled = $true
    }
    finally {
        $Global:DiscoveryPS.Dispose()
        $Global:DiscoveryPS = $null
        $Global:DiscoveryHandle = $null
    }
})

# ---------------------------------------------------------------------------
# Button handlers
# ---------------------------------------------------------------------------
$btnStart.Add_Click({
    $targetInput = $txtTarget.Text.Trim()
    if ([string]::IsNullOrWhiteSpace($targetInput)) {
        [System.Windows.Forms.MessageBox]::Show("Enter a hostname or IP address.", "Missing target") | Out-Null
        return
    }
    if ($Global:DiscoveryPS) { return }  # discovery already in progress

    $Global:Timer.Stop()
    if ($Global:PingCyclePS) {
        try { $Global:PingCyclePS.Dispose() } catch { }
        $Global:PingCyclePS = $null
        $Global:PingCycleHandle = $null
    }
    $grid.Rows.Clear()
    $Global:Hops = @()
    $Global:TargetHost = $targetInput
    $graphPanel.Invalidate()

    $btnStart.Enabled = $false
    $btnStop.Enabled = $false
    $lblStatus.Text = "Discovering route to $targetInput ..."
    $lblStatus.ForeColor = [System.Drawing.Color]::DarkOrange

    $Global:DiscoveryPS = [powershell]::Create()
    [void]$Global:DiscoveryPS.AddScript($Global:DiscoverScriptText).
        AddArgument($targetInput).
        AddArgument($Global:MaxHops).
        AddArgument($Global:PingTimeoutMs)

    $Global:DiscoveryHandle = $Global:DiscoveryPS.BeginInvoke()
    $Global:DiscoveryTimer.Start()
})

$btnStop.Add_Click({
    $Global:Timer.Stop()
    $btnStop.Enabled = $false
    $btnStart.Enabled = $true
    $lblStatus.Text = "Stopped"
    $lblStatus.ForeColor = [System.Drawing.Color]::DimGray
})

$form.Add_FormClosing({
    $Global:Timer.Stop()
    $Global:Timer.Dispose()
    $Global:DiscoveryTimer.Stop()
    $Global:DiscoveryTimer.Dispose()
    if ($Global:DiscoveryPS) { $Global:DiscoveryPS.Dispose() }
    if ($Global:PingCyclePS) { $Global:PingCyclePS.Dispose() }
})

# ---------------------------------------------------------------------------
# Go
# ---------------------------------------------------------------------------
[System.Windows.Forms.Application]::EnableVisualStyles()
[void]$form.ShowDialog()

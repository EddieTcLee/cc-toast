# cc-toast.ps1 - Claude Code hook -> native Windows toast (no BurntToast)
# Usage (from settings.json hook):
#   powershell -NoProfile -ExecutionPolicy Bypass -File "%USERPROFILE%\.claude\cc-toast.ps1" -Event Stop
# Reads the hook JSON from stdin (session_id, cwd), resolves the session's
# display name via `claude agents --json`, and shows a toast that stays in
# the Action Center so several finished sessions can be reviewed at once.
#
# Per-event sound, the elapsed-time readout, and the optional animated-GIF
# popup (style = "gif") are driven by
#   %USERPROFILE%\.claude\cc-toast.config.json   (created by the installer)
# The UserPromptSubmit event carries no toast: it only stamps a start time so
# the next Stop/Notification can report how long the turn took.

param(
    [ValidateSet('Stop', 'Notification', 'SubagentStop', 'UserPromptSubmit')]
    [string]$Event = 'Stop'
)

$ErrorActionPreference = 'Stop'

# Native exe output is UTF-8; without this, non-ASCII session names arrive mangled.
try { [Console]::OutputEncoding = [Text.Encoding]::UTF8 } catch { }

$claudeDir = Join-Path $env:USERPROFILE '.claude'
$stateDir  = Join-Path $claudeDir 'cc-toast-state'

# ---- 1. hook payload from stdin -------------------------------------------
$sessionId = $null
$cwd = $null
try {
    $raw = [Console]::In.ReadToEnd()
    if ($raw -and $raw.Trim()) {
        $payload = $raw | ConvertFrom-Json
        $sessionId = $payload.session_id
        $cwd = $payload.cwd
    }
} catch { }

# ---- 1a. UserPromptSubmit: stamp the turn start, then leave -----------------
# No toast here. Recording the start on every prompt lets Stop/Notification show
# the turn duration. Kept fast (no `claude agents` call) since it fires often.
if ($Event -eq 'UserPromptSubmit') {
    if ($sessionId) {
        try {
            if (-not (Test-Path $stateDir)) { New-Item $stateDir -ItemType Directory -Force | Out-Null }
            Set-Content -Path (Join-Path $stateDir "$sessionId.txt") -Value ([DateTime]::UtcNow.Ticks) -Encoding ASCII
        } catch { }
    }
    return
}

if (-not $cwd) { $cwd = (Get-Location).Path }
$project = Split-Path $cwd -Leaf

# ---- 2. load config (per-event sound + elapsed toggle) ---------------------
# Defaults mirror the installer: only the "waiting for you" toast makes noise.
$config = [PSCustomObject]@{
    sound       = [PSCustomObject]@{ Stop = $false; Notification = $true; SubagentStop = $false }
    showElapsed = $true
}
$configPath = Join-Path $claudeDir 'cc-toast.config.json'
if (Test-Path $configPath) {
    try {
        $loaded = Get-Content $configPath -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($loaded) { $config = $loaded }
    } catch { }
}

# ---- 2a. per-event sound (shared by native toast and GIF popup) -----------
# cc-toast.config.json > sound.<Event> accepts:
#   false / "" / "off"        -> silent
#   true  / "default"         -> the default notification sound
#   "C:\\path\\ding.wav"      -> your own .wav (played via SoundPlayer)
#   "asterisk"|"beep"|"exclamation"|"hand"|"question" -> a built-in system sound
#   "ms-winsoundevent:Notification.IM" -> a named Windows sound (toast-native;
#                                          the GIF popup approximates it)
function Get-SoundSpec($val) {
    if ($val -is [bool]) { if ($val) { return @{ kind = 'default' } } else { return @{ kind = 'silent' } } }
    $s = ("$val").Trim()
    if (-not $s -or $s -ieq 'off' -or $s -ieq 'false') { return @{ kind = 'silent' } }
    if ($s -ieq 'true' -or $s -ieq 'default')          { return @{ kind = 'default' } }
    if ($s -like 'ms-winsoundevent:*')                 { return @{ kind = 'winsound'; value = $s } }
    if ($s -match '\.wav$')                            { return @{ kind = 'wav'; value = $s } }
    if (@('asterisk','beep','exclamation','hand','question') -contains $s.ToLower()) { return @{ kind = 'system'; value = $s.ToLower() } }
    return @{ kind = 'default' }
}
# Play a resolved spec ourselves (used by the GIF popup always, and by the toast
# path for kinds the toast's own <audio> can't express). -Sync blocks until a
# .wav finishes, needed when the caller is about to exit (the toast process).
function Invoke-SoundSpec($spec, [switch]$Sync) {
    try {
        switch ($spec.kind) {
            'wav'      { $sp = New-Object System.Media.SoundPlayer $spec.value; if ($Sync) { $sp.PlaySync() } else { $sp.Play() } }
            'system'   { $m = @{ asterisk=[System.Media.SystemSounds]::Asterisk; beep=[System.Media.SystemSounds]::Beep; exclamation=[System.Media.SystemSounds]::Exclamation; hand=[System.Media.SystemSounds]::Hand; question=[System.Media.SystemSounds]::Question }; $m[$spec.value].Play() }
            'default'  { [System.Media.SystemSounds]::Asterisk.Play() }
            'winsound' { [System.Media.SystemSounds]::Asterisk.Play() }
        }
    } catch { }
}
$soundVal = $null
try { $soundVal = $config.sound.$Event } catch { }
$soundSpec = Get-SoundSpec $soundVal

# ---- 2b. animated-GIF popup helpers ---------------------------------------
# Native toasts render only the first frame of a GIF, so when style = "gif" we
# use a borderless top-most WinForms window whose PictureBox animates the GIF
# natively. That trades away Action Center stacking and the DND allow-list, so
# it is opt-in and only used when a GIF is actually configured for the event.
#
# Slots keep concurrent popups from overlapping: each process reserves the
# lowest free slot (stacking upward from the bottom-right) and frees it on
# close. A named mutex guards the shared slot file across the separate
# powershell.exe processes that each hook invocation spawns.
function Get-GifSlot {
    $m = New-Object System.Threading.Mutex($false, 'cc-toast-gif-slots')
    [void]$m.WaitOne(2000)
    try {
        if (-not (Test-Path $stateDir)) { New-Item $stateDir -ItemType Directory -Force | Out-Null }
        $f = Join-Path $stateDir 'gif-slots.txt'
        $used = @()
        if (Test-Path $f) {
            $used = @(Get-Content $f -ErrorAction SilentlyContinue | Where-Object { $_ -match '^\d+$' } | ForEach-Object { [int]$_ })
        }
        $slot = 0
        while ($used -contains $slot) { $slot++ }
        Set-Content -Path $f -Value (@($used + $slot) | Sort-Object -Unique)
        return $slot
    } finally { $m.ReleaseMutex(); $m.Dispose() }
}
function Clear-GifSlot([int]$slot) {
    $m = New-Object System.Threading.Mutex($false, 'cc-toast-gif-slots')
    [void]$m.WaitOne(2000)
    try {
        $f = Join-Path $stateDir 'gif-slots.txt'
        if (Test-Path $f) {
            $used = @(Get-Content $f -ErrorAction SilentlyContinue | Where-Object { $_ -match '^\d+$' } | ForEach-Object { [int]$_ } | Where-Object { $_ -ne $slot })
            Set-Content -Path $f -Value $used
        }
    } finally { $m.ReleaseMutex(); $m.Dispose() }
}
function Show-GifPopup([string]$gifPath, [string]$heading, [string]$body, [string]$sub, [int]$durationSec, $soundSpec) {
    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -AssemblyName System.Drawing

    $slot = 0
    try { $slot = Get-GifSlot } catch { }

    $form = New-Object System.Windows.Forms.Form
    $form.FormBorderStyle = 'None'
    $form.StartPosition   = 'Manual'
    $form.TopMost         = $true
    $form.ShowInTaskbar   = $false
    $form.BackColor       = [System.Drawing.Color]::FromArgb(24, 24, 27)
    $form.Width  = 340
    $form.Height = 196

    $pic = New-Object System.Windows.Forms.PictureBox
    $pic.SetBounds(0, 0, 340, 118)
    $pic.SizeMode  = 'Zoom'
    $pic.BackColor = $form.BackColor
    try { $pic.Image = [System.Drawing.Image]::FromFile($gifPath) } catch { }
    $form.Controls.Add($pic)

    # (text, y, pt-size, r, g, b, bold) -> a Label added to the form
    $mk = {
        param($text, $y, $size, $r, $g, $b, $bold)
        $l = New-Object System.Windows.Forms.Label
        $l.Text = $text
        $l.SetBounds(10, $y, 320, 24)
        $l.ForeColor = [System.Drawing.Color]::FromArgb($r, $g, $b)
        $fs = if ($bold) { [System.Drawing.FontStyle]::Bold } else { [System.Drawing.FontStyle]::Regular }
        $l.Font = New-Object System.Drawing.Font('Segoe UI', $size, $fs)
        $l.BackColor    = $form.BackColor
        $l.AutoEllipsis = $true
        $form.Controls.Add($l)
    }
    & $mk $heading 120 8  150 150 160 $false
    & $mk $body    140 11 240 240 245 $true
    & $mk $sub     168 8  120 120 130 $false

    $close = { $form.Close() }
    $form.Add_Click($close)
    $pic.Add_Click($close)

    $timer = New-Object System.Windows.Forms.Timer
    $timer.Interval = [Math]::Max(1000, $durationSec * 1000)
    $timer.Add_Tick({ $timer.Stop(); $form.Close() })

    $wa = [System.Windows.Forms.Screen]::PrimaryScreen.WorkingArea
    $margin = 12; $gap = 8
    $x = $wa.Right - $form.Width - $margin
    $y = $wa.Bottom - $form.Height - $margin - ($slot * ($form.Height + $gap))
    if ($y -lt $wa.Top) { $y = $wa.Top + $margin }   # stacked past the top -> clamp
    $form.Location = New-Object System.Drawing.Point($x, $y)

    if ($soundSpec) { Invoke-SoundSpec $soundSpec }

    $timer.Start()
    try { [void]$form.ShowDialog() }
    finally {
        $timer.Dispose()
        if ($pic.Image) { $pic.Image.Dispose() }
        $form.Dispose()
        try { Clear-GifSlot $slot } catch { }
    }
}

# ---- 3. resolve the session display name ----------------------------------
# Hook stdin has no name field, so look it up by session_id. Falls back to the
# project folder when the daemon is unreachable or the id is not listed.
$label = $project
if ($sessionId) {
    try {
        $sessions = & claude agents --json --all 2>$null | ConvertFrom-Json
        $match = $sessions | Where-Object { $_.sessionId -eq $sessionId } | Select-Object -First 1
        if ($match -and $match.name) { $label = $match.name }
    } catch { }
}

# ---- 4. elapsed since the turn started ------------------------------------
function Format-Elapsed([TimeSpan]$t) {
    if ($t.TotalSeconds -lt 1)  { return '<1s' }
    if ($t.TotalSeconds -lt 60) { return ('{0}s' -f [int]$t.TotalSeconds) }
    if ($t.TotalMinutes -lt 60) { return ('{0}m {1}s' -f [int]$t.Minutes, [int]$t.Seconds) }
    return ('{0}h {1}m' -f [int][Math]::Floor($t.TotalHours), [int]$t.Minutes)
}

$elapsed = $null
if ($config.showElapsed -and $sessionId) {
    $stateFile = Join-Path $stateDir "$sessionId.txt"
    if (Test-Path $stateFile) {
        try {
            $startTicks = [long]((Get-Content $stateFile -Raw).Trim())
            $span = [TimeSpan]::FromTicks([DateTime]::UtcNow.Ticks - $startTicks)
            if ($span.Ticks -gt 0) { $elapsed = Format-Elapsed $span }
        } catch { }
    }
}

# ---- 5. build the toast ----------------------------------------------------
switch ($Event) {
    'Notification' { $heading = 'Claude Code - waiting for you'; $glyph = '[?]' }
    'SubagentStop' { $heading = 'Claude Code - subagent done';   $glyph = '[.]' }
    default        { $heading = 'Claude Code - done';            $glyph = '[v]' }
}

function ConvertTo-XmlText([string]$s) {
    if ($null -eq $s) { return '' }
    $s.Replace('&', '&amp;').Replace('<', '&lt;').Replace('>', '&gt;').Replace('"', '&quot;')
}

$labelLine = "$glyph $label"
if ($elapsed) { $labelLine = "$glyph $label  -  $elapsed" }
$line1 = ConvertTo-XmlText $labelLine
$line2 = ConvertTo-XmlText $cwd

# style = "gif": show the animated popup instead of the native toast when a GIF
# is configured for this event; otherwise fall through to the toast below.
$style = 'toast'
try { if ($config.style) { $style = [string]$config.style } } catch { }
if ($style -eq 'gif') {
    $gifPath = $null
    try { $gifPath = [string]$config.gif.$Event } catch { }
    if ($gifPath -and (Test-Path $gifPath)) {
        $dur = 6
        try { if ($config.gifDurationSec) { $dur = [int]$config.gifDurationSec } } catch { }
        Show-GifPopup -gifPath $gifPath -heading $heading -body $labelLine -sub $cwd -durationSec $dur -soundSpec $soundSpec
        return
    }
}

# Native toast path. Sound is silent by default; see Get-SoundSpec for the
# accepted cc-toast.config.json > sound.<Event> values. wav/system sounds can't
# ride the toast's <audio>, so those show a silent toast and we play them below.
switch ($soundSpec.kind) {
    'default'  { $audioXml = '<audio src="ms-winsoundevent:Notification.Default" />' }
    'winsound' { $audioXml = '<audio src="' + (ConvertTo-XmlText $soundSpec.value) + '" />' }
    default    { $audioXml = '<audio silent="true" />' }
}

# NO click action. `vscode://file/<folder>` was tried and is destructive: the
# running VS Code instance opens the folder in the *focused* window, replacing
# that window's workspace and killing every terminal in it - so clicking a
# toast about window D while reading window A tears down A's agents.
# Anything reinstated here must focus an existing window, never open a folder.

[Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType = WindowsRuntime] | Out-Null
[Windows.Data.Xml.Dom.XmlDocument, Windows.Data.Xml.Dom, ContentType = WindowsRuntime] | Out-Null

$xml = @"
<toast scenario="urgent">
  <visual>
    <binding template="ToastGeneric">
      <text>$( ConvertTo-XmlText $heading )</text>
      <text>$line1</text>
      <text placement="attribution">$line2</text>
    </binding>
  </visual>
  $audioXml
</toast>
"@

$doc = New-Object Windows.Data.Xml.Dom.XmlDocument
$doc.LoadXml($xml)

$toast = New-Object Windows.UI.Notifications.ToastNotification $doc
# Distinct Tag per session so 10 agents produce 10 separate toasts instead of
# the system collapsing them into one. Tag is capped at 64 chars.
if ($sessionId) { $toast.Tag = $sessionId.Substring(0, [Math]::Min(16, $sessionId.Length)) }
$toast.Group = 'claude-code'

# Own AUMID registered under HKCU\Software\Classes\AppUserModelId\ClaudeCode.
# Keeping a dedicated identity means the Do Not Disturb priority allow-list
# (AllowUrgentNotifications) applies to Claude Code only, not to every toast
# some other app happens to send.
$aumid = 'ClaudeCode'
[Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier($aumid).Show($toast)

# wav/system sounds aren't expressible in the toast's <audio>, so play them
# ourselves. -Sync keeps this process alive until a .wav finishes (a fired-and-
# forgotten SoundPlayer.Play would be cut off when the hook process exits).
if ($soundSpec.kind -eq 'wav')        { Invoke-SoundSpec $soundSpec -Sync }
elseif ($soundSpec.kind -eq 'system') { Invoke-SoundSpec $soundSpec }

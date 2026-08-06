# install-cc-toast.ps1 - set up Claude Code toast notifications on a new machine.
#
# Copy this file together with cc-toast.ps1 (and optional gif\ and snd\ folders
# of animated GIFs and notification sounds) into the same folder, then run:
#   powershell -NoProfile -ExecutionPolicy Bypass -File .\install-cc-toast.ps1
#
# Idempotent: safe to re-run. Nothing here needs administrator rights - every
# change lives under HKCU and the user profile.
#
#   -Uninstall     remove the hooks, the script, state, and the AUMID registration
#   -PurgeConfig   with -Uninstall, also delete cc-toast.config.json

param(
    [switch]$Uninstall,
    [switch]$PurgeConfig
)

$ErrorActionPreference = 'Stop'

$claudeDir  = Join-Path $env:USERPROFILE '.claude'
$target     = Join-Path $claudeDir 'cc-toast.ps1'
$settings   = Join-Path $claudeDir 'settings.json'
$configPath = Join-Path $claudeDir 'cc-toast.config.json'
$stateDir   = Join-Path $claudeDir 'cc-toast-state'
$gifDir     = Join-Path $claudeDir 'gif'
$sndDir     = Join-Path $claudeDir 'snd'
$aumidKey   = 'HKCU:\Software\Classes\AppUserModelId\ClaudeCode'
$notifKey   = 'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Notifications\Settings\ClaudeCode'
$marker     = 'cc-toast.ps1'

function Write-Step($msg) { Write-Host "  $msg" }

# ---------------------------------------------------------------- settings.json
# Read/patch/write rather than overwrite: the file also holds permissions,
# plugins and any other hooks the machine already has.
function Get-Settings {
    if (Test-Path $settings) {
        return (Get-Content $settings -Raw -Encoding UTF8 | ConvertFrom-Json)
    }
    return (New-Object PSObject)
}

function Save-Settings($obj) {
    # Depth 10: the default of 2 silently flattens the nested hooks arrays.
    $json = $obj | ConvertTo-Json -Depth 10
    [IO.File]::WriteAllText($settings, $json, (New-Object Text.UTF8Encoding $false))
}

function Test-HasMember($obj, $name) {
    return [bool]($obj.PSObject.Properties.Name -contains $name)
}

function Remove-ToastHooks($cfg) {
    if (-not (Test-HasMember $cfg 'hooks')) { return $cfg }
    foreach ($evt in @('Stop', 'Notification', 'SubagentStop', 'UserPromptSubmit')) {
        if (-not (Test-HasMember $cfg.hooks $evt)) { continue }
        $kept = @()
        foreach ($group in @($cfg.hooks.$evt)) {
            $inner = @($group.hooks | Where-Object { $_.command -notlike "*$marker*" })
            if ($inner.Count -gt 0) {
                $group.hooks = $inner
                $kept += $group
            }
        }
        if ($kept.Count -gt 0) {
            $cfg.hooks.$evt = $kept
        } else {
            $cfg.hooks.PSObject.Properties.Remove($evt)
        }
    }
    return $cfg
}

function Add-ToastHook($cfg, [string]$evt) {
    if (-not (Test-HasMember $cfg 'hooks')) {
        $cfg | Add-Member -NotePropertyName hooks -NotePropertyValue (New-Object PSObject)
    }
    $entry = [PSCustomObject]@{
        type    = 'command'
        command = "& `"`$env:USERPROFILE\.claude\cc-toast.ps1`" -Event $evt"
        shell   = 'powershell'
        timeout = 15
    }
    if (Test-HasMember $cfg.hooks $evt) {
        # Append to the first group so an existing sound hook keeps working.
        $groups = @($cfg.hooks.$evt)
        $groups[0].hooks = @($groups[0].hooks) + $entry
        $cfg.hooks.$evt = $groups
    } else {
        $cfg.hooks | Add-Member -NotePropertyName $evt -NotePropertyValue @(
            [PSCustomObject]@{ hooks = @($entry) }
        ) -Force
    }
    return $cfg
}

# ------------------------------------------------------------------- uninstall
if ($Uninstall) {
    Write-Host "`nRemoving Claude Code toast notifications..." -ForegroundColor Yellow
    $cfg = Remove-ToastHooks (Get-Settings)
    Save-Settings $cfg
    Write-Step 'hooks removed from settings.json'
    foreach ($k in @($aumidKey, $notifKey)) {
        if (Test-Path $k) { Remove-Item $k -Recurse -Force; Write-Step "removed $k" }
    }
    if (Test-Path $target) { Remove-Item $target -Force; Write-Step 'removed cc-toast.ps1' }
    if (Test-Path $stateDir) { Remove-Item $stateDir -Recurse -Force; Write-Step 'removed cc-toast-state' }
    if (Test-Path $gifDir) { Remove-Item $gifDir -Recurse -Force; Write-Step 'removed gif' }
    if (Test-Path $sndDir) { Remove-Item $sndDir -Recurse -Force; Write-Step 'removed snd' }
    # Config is left in place on purpose so a re-install keeps the user's sound
    # choices; pass -PurgeConfig alongside -Uninstall to drop it too.
    if ($PurgeConfig -and (Test-Path $configPath)) { Remove-Item $configPath -Force; Write-Step 'removed cc-toast.config.json' }
    Write-Host "Done.`n" -ForegroundColor Green
    return
}

Write-Host "`nInstalling Claude Code toast notifications..." -ForegroundColor Cyan

# ---------------------------------------------------- 1. copy the toast script
$source = Join-Path $PSScriptRoot 'cc-toast.ps1'
if (-not (Test-Path $source)) {
    throw "cc-toast.ps1 not found next to this installer (looked in $PSScriptRoot)"
}
if (-not (Test-Path $claudeDir)) { New-Item $claudeDir -ItemType Directory -Force | Out-Null }
if ((Resolve-Path $source).Path -ne $target) {
    Copy-Item $source $target -Force
}
Write-Step "script -> $target"

# ------------------------------------------------ 1b. copy GIF assets (if any)
# The animated-GIF popup (style = "gif") reads from ~/.claude/gif so the config
# can use one portable path on every machine. Assets ship in a gif\ folder next
# to this installer; copy whatever is there.
$gifSource = Join-Path $PSScriptRoot 'gif'
$gifCopied = $false
if (Test-Path $gifSource) {
    if (-not (Test-Path $gifDir)) { New-Item $gifDir -ItemType Directory -Force | Out-Null }
    $gifs = @(Get-ChildItem $gifSource -Filter *.gif -File -ErrorAction SilentlyContinue)
    foreach ($g in $gifs) { Copy-Item $g.FullName (Join-Path $gifDir $g.Name) -Force }
    if ($gifs.Count -gt 0) { $gifCopied = $true; Write-Step "$($gifs.Count) GIF(s) -> $gifDir" }
}

# ------------------------------------------------ 1c. copy sound assets (if any)
# Custom notification .wav files ship in a snd\ folder next to this installer and
# are copied to ~/.claude/snd so the config can reference one portable path.
$sndSource = Join-Path $PSScriptRoot 'snd'
$sndCopied = $false
if (Test-Path $sndSource) {
    if (-not (Test-Path $sndDir)) { New-Item $sndDir -ItemType Directory -Force | Out-Null }
    $wavs = @(Get-ChildItem $sndSource -Filter *.wav -File -ErrorAction SilentlyContinue)
    foreach ($w in $wavs) { Copy-Item $w.FullName (Join-Path $sndDir $w.Name) -Force }
    if ($wavs.Count -gt 0) { $sndCopied = $true; Write-Step "$($wavs.Count) sound(s) -> $sndDir" }
}

# ------------------------------------------------------- 2. register the AUMID
# A dedicated identity means the Do Not Disturb allow-list applies to Claude
# Code alone, and the Action Center labels the toast "Claude Code".
if (-not (Test-Path $aumidKey)) { New-Item $aumidKey -Force | Out-Null }
New-ItemProperty $aumidKey -Name DisplayName    -Value 'Claude Code' -PropertyType String -Force | Out-Null
New-ItemProperty $aumidKey -Name ShowInSettings -Value 1             -PropertyType DWord  -Force | Out-Null
Write-Step 'AUMID "ClaudeCode" registered'

# ------------------------------------------- 3. prime + allow urgent (beats DND)
# Windows creates the per-app Settings key the first time an AUMID shows a
# toast, so show one before flipping the priority flag.
[Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType = WindowsRuntime] | Out-Null
[Windows.Data.Xml.Dom.XmlDocument, Windows.Data.Xml.Dom, ContentType = WindowsRuntime] | Out-Null
$doc = New-Object Windows.Data.Xml.Dom.XmlDocument
$doc.LoadXml('<toast scenario="urgent"><visual><binding template="ToastGeneric"><text>Claude Code</text><text>Notifications installed</text></binding></visual><audio silent="true"/></toast>')
$toast = New-Object Windows.UI.Notifications.ToastNotification $doc
$toast.Tag = 'cc-install'; $toast.Group = 'claude-code'
[Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier('ClaudeCode').Show($toast)
Start-Sleep -Milliseconds 800

if (-not (Test-Path $notifKey)) { New-Item $notifKey -Force | Out-Null }
New-ItemProperty $notifKey -Name AllowUrgentNotifications -Value 1 -PropertyType DWord -Force | Out-Null
Write-Step 'priority notification enabled (banner shows even under Do Not Disturb)'

# --------------------------------------------------- 4. default config (once)
# Only write if absent so re-running the installer preserves the user's edits.
# sound: per-event on/off. showElapsed: put the turn duration on the toast.
if (-not (Test-Path $configPath)) {
    # If a done.gif shipped with the installer, default to the animated popup and
    # point at the portable ~/.claude/gif copy; otherwise stay on native toasts.
    $doneGif = Join-Path $gifDir 'done.gif'
    $useGif  = $gifCopied -and (Test-Path $doneGif)
    $notifWav = Join-Path $sndDir 'notify.wav'
    $useSnd   = $sndCopied -and (Test-Path $notifWav)
    $defaultConfig = [ordered]@{
        # "toast" = native Windows notification. "gif" = borderless popup that
        # plays an animated GIF; falls back to a toast for any event whose gif
        # path below is empty or missing.
        style = if ($useGif) { 'gif' } else { 'toast' }
        gif = [ordered]@{
            Stop         = if ($useGif) { $doneGif } else { '' }
            Notification = if ($useGif) { $doneGif } else { '' }
            SubagentStop = ''
        }
        gifDurationSec = 6          # keep under the hook timeout (15s)
        # per-event sound. accepts: false/"" (silent), true/"default",
        # a .wav path, a system sound ("asterisk"|"beep"|"exclamation"|"hand"|
        # "question"), or "ms-winsoundevent:Notification.IM" etc.
        sound = [ordered]@{
            Stop         = if ($useSnd) { $notifWav } else { $false }
            Notification = if ($useSnd) { $notifWav } else { $true }
            SubagentStop = $false   # subagent done - silent
        }
        showElapsed = $true
    }
    $json = $defaultConfig | ConvertTo-Json -Depth 5
    [IO.File]::WriteAllText($configPath, $json, (New-Object Text.UTF8Encoding $false))
    Write-Step "config -> $configPath"
} else {
    Write-Step 'config already present - left untouched'
}

# ------------------------------------------------------------ 5. wire the hooks
# UserPromptSubmit carries no toast; it only stamps the turn start so the next
# Stop/Notification can report how long the turn ran.
$cfg = Remove-ToastHooks (Get-Settings)   # drop stale copies before re-adding
$cfg = Add-ToastHook $cfg 'Stop'
$cfg = Add-ToastHook $cfg 'Notification'
$cfg = Add-ToastHook $cfg 'SubagentStop'
$cfg = Add-ToastHook $cfg 'UserPromptSubmit'
Save-Settings $cfg
Write-Step 'Stop + Notification + SubagentStop + UserPromptSubmit hooks written to settings.json'

# ----------------------------------------------------------------- 6. warnings
$vscode = 'HKCU:\Software\Classes\vscode\shell\open\command'
if (-not (Test-Path $vscode)) {
    Write-Warning 'vscode:// protocol handler not registered - clicking a toast will do nothing. Install VS Code, or edit the launch URI in cc-toast.ps1.'
}
if (-not (Get-Command claude -ErrorAction SilentlyContinue)) {
    Write-Warning 'claude CLI not on PATH - toasts will fall back to the folder name instead of the session name.'
}

Write-Host "`nDone. Restart any running Claude Code sessions to pick up the hooks.`n" -ForegroundColor Green

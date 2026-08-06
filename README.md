# cc-toast — Windows notifications for Claude Code

Native Windows notifications when a [Claude Code](https://claude.com/claude-code)
session finishes, waits for you, or a subagent completes — **no third-party
PowerShell modules** (no BurntToast). Optionally shows an **animated GIF popup**
and the **duration of each turn**.

- **Zero admin rights.** Everything lives under `%USERPROFILE%\.claude` and `HKCU`.
- **Survives Do Not Disturb.** Registers its own app identity so its toasts stay
  on the priority allow-list without affecting any other app.
- **One toast per session.** Ten agents finishing produce ten separate,
  reviewable notifications in the Action Center instead of one collapsed blob.
- **Idempotent installer.** Safe to re-run; preserves your existing hooks and
  settings.

![toast + gif modes](gif/done.gif)

---

## Requirements

- Windows 10 / 11
- Windows PowerShell 5.1 (`powershell.exe`, ships with Windows)
- [Claude Code](https://claude.com/claude-code) installed
- (Optional) the `claude` CLI on `PATH`, so toasts show the session's name
  instead of the folder name

## Install

Clone or download this folder, then from inside it run:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\install-cc-toast.ps1
```

The installer:

1. Copies `cc-toast.ps1` to `%USERPROFILE%\.claude\cc-toast.ps1`.
2. Copies any GIFs in `gif\` to `%USERPROFILE%\.claude\gif\`.
3. Registers the `ClaudeCode` app identity (AUMID) so notifications are labelled
   "Claude Code" and can beat Do Not Disturb.
4. Writes a default `cc-toast.config.json` (only if one doesn't already exist).
5. Wires four hooks into `%USERPROFILE%\.claude\settings.json`:
   `Stop`, `Notification`, `SubagentStop`, `UserPromptSubmit`.

> **Restart any running Claude Code sessions** afterwards — hooks are loaded at
> session start.

## Uninstall

```powershell
# remove hooks, script, GIFs, state, and the app identity (keeps your config)
powershell -NoProfile -ExecutionPolicy Bypass -File .\install-cc-toast.ps1 -Uninstall

# also delete cc-toast.config.json
powershell -NoProfile -ExecutionPolicy Bypass -File .\install-cc-toast.ps1 -Uninstall -PurgeConfig
```

---

## Configuration

Edit `%USERPROFILE%\.claude\cc-toast.config.json`. No need to touch the script.

```jsonc
{
  // "toast" = native Windows notification
  // "gif"   = borderless popup that plays an animated GIF
  "style": "gif",

  // per-event GIF path (used only when style = "gif").
  // an empty string falls back to a native toast for that event.
  "gif": {
    "Stop":         "C:\\Users\\you\\.claude\\gif\\done.gif",
    "Notification": "C:\\Users\\you\\.claude\\gif\\done.gif",
    "SubagentStop": ""
  },

  // how long the GIF popup stays up. keep under the hook timeout (15s).
  "gifDurationSec": 6,

  // per-event sound. silent by default so a burst of finished sessions
  // stays quiet. each event accepts:
  //   false / "" / "off"       → silent
  //   true  / "default"        → the default notification sound
  //   "C:\\path\\ding.wav"     → your own .wav file
  //   "asterisk" | "beep" | "exclamation" | "hand" | "question"  → a system sound
  //   "ms-winsoundevent:Notification.IM"  → a named Windows sound
  "sound": {
    "Stop":         false,
    "Notification": true,            // e.g. "C:\\Users\\you\\.claude\\ding.wav"
    "SubagentStop": false
  },

  // show how long the turn took on the notification
  "showElapsed": true
}
```

> JSON paths use double backslashes (`\\`).

### Using your own GIF

Drop a `.gif` into the repo's `gif\` folder and re-run the installer (it copies
everything in `gif\` to `%USERPROFILE%\.claude\gif\`), then point the `gif` paths
in the config at it. You can give each event a different GIF. The popup's image
area is 340×118 and scales the GIF to fit.

---

## Events

| Event              | When it fires                        | Default |
|--------------------|--------------------------------------|---------|
| `Stop`             | Claude finishes a turn               | notify  |
| `Notification`     | Claude is waiting for your input     | notify + sound |
| `SubagentStop`     | A subagent finishes                  | notify (silent) |
| `UserPromptSubmit` | You send a message                   | no notification — only records the turn's start time so the next `Stop`/`Notification` can report the elapsed duration |

## How it works

- Claude Code fires the hooks in `settings.json`, piping a small JSON payload
  (`session_id`, `cwd`) to `cc-toast.ps1` on stdin.
- The script resolves the session's display name via `claude agents --json`,
  falling back to the working-directory folder name if the CLI isn't available.
- **Native toast mode** builds a `ToastGeneric` toast via WinRT. Each session
  gets a distinct `Tag` so notifications don't collapse into one, and a dedicated
  AUMID (`ClaudeCode`) so the `AllowUrgentNotifications` priority flag applies to
  Claude Code alone.
- **GIF mode** — because native toasts render only the *first frame* of a GIF —
  falls back to a borderless, top-most WinForms window whose `PictureBox`
  animates the GIF. Concurrent popups reserve stacking "slots" (guarded by a
  named mutex) so they tile upward from the bottom-right instead of overlapping.

### Why toasts have no click action

Opening a folder via `vscode://file/<folder>` was tried and removed: VS Code
opens the folder in the **focused** window, replacing that window's workspace and
killing its terminals — so clicking a toast about one window can tear down the
agents running in another. Any future click action must *focus* an existing
window, never open a folder.

## Trade-offs of GIF mode

The animated popup is a plain window, so compared to native toasts it gives up:

- Action Center history (it's transient — gone when it closes)
- The Do Not Disturb priority allow-list
- The system's own stacking/theming

Each popup is a separate process that loads its own copy of the GIF, so firing
many at once costs some memory/CPU. Use `style: "toast"` if you'd rather keep the
native behaviour.

## Troubleshooting

- **No notification at all** — restart your Claude Code session (hooks load at
  start). Check that the hooks exist in `%USERPROFILE%\.claude\settings.json`.
- **Toast shows the folder name, not the session name** — the `claude` CLI isn't
  on `PATH`; this is a graceful fallback, everything else still works.
- **GIF popup doesn't appear** — confirm `style` is `"gif"` and the `gif` path
  for that event points to an existing file; otherwise it falls back to a toast.
- **Elapsed time missing on the first turn** — the start timestamp is recorded on
  `UserPromptSubmit`, so the very first `Stop` after (re)install has nothing to
  measure against. It appears from the next turn on.

## Files

```
cc-toast.ps1           the hook — shows the notification
install-cc-toast.ps1   installer / uninstaller
gif/                   animated GIF assets copied to ~/.claude/gif
snd/                   notification .wav assets copied to ~/.claude/snd
```

Installed to `%USERPROFILE%\.claude\`: `cc-toast.ps1`, `cc-toast.config.json`,
`gif\`, `snd\`, and `cc-toast-state\` (per-session turn timestamps).

## License

MIT — see [LICENSE](LICENSE).

The bundled `gif/done.gif` (an original animation) and `snd/notify.wav` (an
original synthesized sound) are generated for this project and released under the
same license — replace them with your own freely.

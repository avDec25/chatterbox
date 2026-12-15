# Chatterbox

Chatterbox is a native macOS menu bar app that shows one activity tile for every live Claude Code or Codex CLI chat on your Mac. The tiles sit in a stack on the left edge of the primary display, so you can see which chats are working, waiting on you, or finished, and jump to any of them with a click.

Icon sources are [Claude](https://claude.com/icon.svg) and [Codex from Lobe Icons](https://lobehub.com/icons/codex).

## What it provides

- **One tile per live chat.** Each tile shows the provider icon, host app, project, current activity, the tool in use when known, and a short **Last** preview of the most recent completed assistant reply. The preview stays visible while a new turn runs.
- **Activity states.** Working, Using a tool, Waiting for input, Waiting for approval, Ready, Error, and Activity unknown. Each state has its own color and status bar, and in-progress states animate. Animation stops when Reduce Motion is on.
- **Click to focus.** Clicking a tile brings that chat forward, selecting the exact terminal window, tab, or split pane where the host allows it. Tiles that can open a chat are buttons. Informational tiles are not clickable.
- **Focus outline.** A white or black outline follows the chat tab or pane that currently has focus, including when you switch to it outside Chatterbox. After you click a tile, the destination window briefly pulses.
- **Drag to reorder.** Drag tiles to rearrange them, or use **Move Up** and **Move Down** in a tile’s context menu. The order is remembered across launches.
- **Native appearance.** On macOS 26 or later, tiles use Liquid Glass. Earlier versions use a standard material. Tiles follow light and dark mode, and they honor Increase Contrast, Reduce Transparency, Reduce Motion, and VoiceOver. Tooltips and accessibility labels carry the full status.
- **Menu bar controls.** Hide or show the stack, enable or disable launch at login, toggle **Always on Top**, view integration details, enable focus detection, and list every live chat. Clicking a chat in the list focuses it. The menu also shows the version and a quit item.
- **Launch at login.** On first launch, Chatterbox offers to start at login. You can change this later from the menu or a tile’s context menu.
- **Local only.** All processing happens on-device. See [Privacy](#privacy).

## Build and run

Requires macOS 13 or later and the Xcode command-line tools.

```sh
./scripts/build-app
open dist/Chatterbox.app
```

Start the app with `open -n dist/Chatterbox.app --args --demo` to preview every activity state with sample chats.

The app bundles with a local ad hoc signature by default. For Developer ID signing and notarization, set `CHATTERBOX_SIGN_IDENTITY` and `CHATTERBOX_NOTARY_PROFILE` before building. The notarization profile must already exist in the Keychain.

### Command line

```
Chatterbox [--demo | scan | hook-config claude|codex]
```

| Command | Purpose |
| --- | --- |
| `scan` | Print each detected chat as provider, host, activity, and focus action. |
| `hook-config claude` / `hook-config codex` | Print a hook configuration that points at this binary. |
| `--demo` | Launch with sample chats. |

## How chats are discovered

Chatterbox finds interactive Claude Code and Codex CLI processes that run in a terminal.

- **Claude Code** is read from its live per-process session file. Previews come from the session’s local JSONL transcript.
- **Codex** is read from its local SQLite turn history, which Chatterbox never modifies. It supplies status, tool type, and final messages. A thread is matched to a terminal by an explicit resume ID, a hook, or a unique Codex thread created in the same directory at process launch. If you switch threads inside an existing Codex terminal, use hooks to report the new thread ID.
- **Hooks** distinguish **Waiting for approval** for permission or plan prompts from **Waiting for input** for questions reported by the provider. Follow-up hooks update the status when the session resumes, stops, or is interrupted. Prompt detection depends on the events exposed by the installed CLI.

### Enable hooks

Generate the configuration with the app binary at its final location so the commands point at a stable path. If you configured hooks for an earlier version, regenerate the configuration and add any new event handlers.

```sh
chatterbox="$PWD/dist/Chatterbox.app/Contents/MacOS/Chatterbox"
"$chatterbox" hook-config claude > chatterbox-claude-hooks.json
"$chatterbox" hook-config codex > chatterbox-codex-hooks.json
```

- **Claude Code.** To try the hooks in one session, run `claude --settings "$PWD/chatterbox-claude-hooks.json"`. To use them everywhere, append the generated handlers to the matching entries under `hooks` in `${CLAUDE_CONFIG_DIR:-$HOME/.claude}/settings.json`.
- **Codex CLI.** Add the generated handlers to `${CODEX_HOME:-$HOME/.codex}/hooks.json`, preserving existing handlers in the same event arrays. Start a new session, open Codex’s `/hooks` panel, and review the Chatterbox commands. If hooks run from Codex’s shared app-server process and the app shows unknown activity, run `codex --no-daemon` so each hook can be tied to its terminal process.

## Host coverage

| Host | Behavior |
| --- | --- |
| Terminal.app | Selects the live tab by its terminal device. macOS may ask for Automation access on first click. |
| iTerm2 | Selects the live window, tab, and split session by terminal device. macOS may ask for Automation access on first click. |
| Ghostty | Selects the live split pane in builds whose AppleScript dictionary exposes both terminal `tty` and `focus`. Older builds open Ghostty without selecting a pane. Exact pane selection was validated against the scripting dictionary and still needs an end-to-end test on a live Ghostty install. |
| Other surfaces | VS Code, provider desktop apps, browsers, SSH sessions, and exact tmux pane selection need additional integrations. |

### Focus detection

Select **Enable Focus Detection…** from the menu to grant the permission for the active host. Terminal, iTerm2, and supported Ghostty versions use macOS Automation to identify the selected terminal.

## Privacy

Chatterbox extracts and shortens completed assistant text locally and keeps previews in memory only. It stores recent hook metadata in `~/Library/Application Support/Chatterbox`. It does not send anything over the network.

## Verify

```sh
./scripts/check-sessions
dist/Chatterbox.app/Contents/MacOS/Chatterbox scan
```

`check-sessions` runs the session, process, Codex activity, and preview checks. For a desktop check, open several chats in the same project across terminal windows, tabs, and split panes. Submit a prompt in one chat at a time, click each tile, close the chats, and confirm that matching tiles change or disappear. Restart Chatterbox while a chat is open to check recovery.

## Project layout

| Path | Contents |
| --- | --- |
| `Sources/Chatterbox/main.swift` | Entry point and command-line modes. |
| `Sources/Chatterbox/Interface.swift` | Tile stack, menu bar item, panel layout, ordering, and launch-at-login. |
| `Sources/Chatterbox/Processes.swift`, `Sessions.swift` | Process scanning, session discovery, hook records, and activity mapping. |
| `Sources/Chatterbox/CodexActivity.swift`, `LastWork.swift` | Codex turn history and Last previews. |
| `Sources/Chatterbox/Focus.swift`, `Focus/`, `CurrentChatFocus.swift`, `WindowFocusPulse.swift` | Focusing chats, per-terminal AppleScript, focus tracking, and the focus pulse. |
| `Sources/Chatterbox/Icons/` | Provider icons and license. |
| `scripts/` | App build and session checks. |
| `Tests/SessionChecks.swift` | Checks run by `scripts/check-sessions`. |

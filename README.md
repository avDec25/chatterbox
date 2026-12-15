# <img src="docs/chatterbox.png" alt="" width="40" height="40" align="absmiddle"> Chatterbox

Chatterbox shows live Claude Code and Codex CLI chats in a stack of macOS activity tiles. See which chats are working, waiting for approval or input, or ready. Each tile previews the latest completed reply and can take you back to its terminal.

## Install

Download the Apple silicon build for macOS 13 or later, unzip it, and move Chatterbox to Applications. The release is ad hoc signed and has no Apple notarization. [Latest release](https://github.com/avDec25/chatterbox/releases/latest)

Chatterbox installs its hooks on first launch and preserves your existing settings. Start new CLI sessions after installation. In Codex, open `/hooks` to review and trust the Chatterbox handlers. If a shared Codex daemon prevents Chatterbox from matching hooks to a terminal, start Codex with `codex --no-daemon`.

## Terminal support

- **Terminal** and **iTerm2** support tab selection. iTerm2 also supports split panes.
- **Ghostty** supports pane selection on builds that expose terminal focus through AppleScript.

Allow Automation access when macOS asks. The Chatterbox menu shows focus permission for the current or most recently used terminal.

## Build from source

With the Xcode command-line tools installed, run:

```sh
./scripts/build-app
open dist/Chatterbox.app
./scripts/check-sessions
```

Run the app binary with `scan` to list detected chats or `install-hooks` to reinstall the handlers. Launch with `--demo` to preview sample tiles.

Chatterbox reads activity locally and keeps reply previews in memory. Hook metadata is stored in `~/Library/Application Support/Chatterbox`.

Icon sources are [Claude](https://claude.com/icon.svg) and [Lobe Icons](https://lobehub.com/icons/codex).

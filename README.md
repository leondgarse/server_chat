# TermiConnect

A Flutter SSH client for Android/Linux with a chat-style UX for Claude Code sessions, terminal commands, tmux, and remote file editing.

## Features

### Shell Tab
- Chat-style terminal: type a command, get the output as a reply bubble
- Command history (↑/↓ in AppBar)
- Stop button cancels a running command mid-execution
- Interactive commands (`vim`, `python`, `ipython`, `claude`, etc.) push a full-screen PTY page (isolated per command)
- `cd` tracks working directory; shared live with Files and Claude tabs

### PTY Tab
- Persistent full-screen `bash` shell using xterm terminal emulator
- Survives tab switches (keeps state via `AutomaticKeepAliveClientMixin`)
- Auto-starts on connect, auto-cd to the current working directory
- **Command suggestions**: as you type, matching commands from `~/.bash_history` appear as tappable chips above the key bar — tap to complete
- Special-keys bar for modifier combos and arrow keys
- Reconnect button when the shell session exits

### Files Tab
- Load a remote file over SSH → edit in a text field → save back
- Path picker browses the remote filesystem via SFTP
- Path field automatically follows the current working directory from Shell
- **Download to public Downloads folder**: files saved to `/storage/emulated/0/Download` on Android (visible to other apps), with fallback paths for other platforms

### Agent Tab
- Lists [Claude Code](https://github.com/anthropics/claude-code) (`~/.claude/projects/<encoded-path>/*.jsonl`) and **Antigravity CLI (`agy`)** (`~/.gemini/antigravity-cli/conversation_summaries.db`) history sessions for the current directory, newest first, with title, age, message count and size
- Tap a session → **Start in Remote Control**: runs `claude --resume <id> --remote-control` (`crc-<id8>`) or `agy --conversation <id> --remote-control` (`arc-<id8>`) in a detached tmux session, so it keeps running after the app disconnects
- **New** starts a fresh `claude --remote-control [name]` or `agy --remote-control` session in the current directory
- Running RC sessions show an `RC` badge; open them to see the live pane output + session URL, attach the terminal (to answer trust / enable prompts), or stop them
- Settings: custom `claude` and `agy` commands (alias / function / path) and optional `--dangerously-skip-permissions`
- Folder picker for working directory; automatically follows Shell/Files current path

### Tmux Tab
- Lists all tmux sessions, windows, and panes in a tree view
- Session-tree expansion state persists across tab switches and app restarts
- Pane layout overview: a scaled diagram showing exact pane positions — tap any pane to jump to that window and focus that pane (one-shot select-pane on attach; from then on tmux's own focus is authoritative)
- Attach to any session/window in a full-screen xterm terminal (no separate "pane mode" — every entry is window mode)
- Mouse support (`tmux set -g mouse on` is sent on attach)
- **Manual zoom toggle** in the AppBar (fullscreen icon): toggles `tmux resize-pane -Z` on the currently-focused pane. Indicator turns blue when zoomed. State syncs from tmux on every refresh, so zoom changes made via `prefix+z` directly are reflected too
- **Copy text from pane**: long-press the terminal (or tap the copy icon in AppBar) to open a bottom sheet showing the captured pane content (`tmux capture-pane`). Use the standard Android selection handles + COPY menu to grab any portion. The sheet auto-refreshes every 1.5s and auto-scrolls to follow new output (pause/play, jump-to-bottom, copy-all buttons available)
- Pinch-to-zoom font sizing (7–28pt range)
- Landscape mode: fullscreen immersive, single-row key bar
- Special-keys bar with CTRL/SHIFT/ALT modifier stacking, arrows, ESC, TAB, HOME, END, DEL, backtick, pipe, RET
- Configurable PREFIX key button: tap sends the prefix immediately; long-press to edit (e.g. `C-b` or `C-s`) — persisted in SharedPreferences
- Drag or mouse-wheel to scroll: enters tmux copy-mode via SSH; exits automatically at the bottom or on any non-arrow key
- Arrow keys Up/Down while in copy-mode continue scrolling; any other key exits copy-mode first
- Long-press arrow keys for continuous repeat (80ms interval)

### Connect Tab
- SSH connection form: host, port, username, password, private key (paste)
- **Local port tunnels**: add `localPort → remotePort` pairs (forwarded to remote `localhost`) — set up before connecting, auto-restored at startup
- Save / load / delete named connection profiles (stored in SharedPreferences)
- Auto-connects to the last-used connection on startup
- Connection status shown as a button in the AppBar of every tab
- **Foreground service while connected**: a persistent low-priority Android notification ("Connected to user@host") keeps the SSH process alive when the app is backgrounded — without this, Android can kill the process under memory pressure, causing silent disconnects mid-interaction

### Theme
- Light, Dark, and System (auto) themes
- Toggle with the sun/moon icon in the AppBar of any tab — change takes effect instantly and is persisted
- xterm terminal views (PTY, Tmux, Shell PTY) use a matching light theme when in light mode

## Shared Current Directory

All editing/execution tabs share a single working-directory state (`AppState.currentPath`):
- **Shell** — updated on every `cd` command
- **Files** — path field follows Shell's directory automatically (unless a file is already open)
- **Claude** — lists history sessions of the current path (reloads when the path changes)

## Special Keys Bar

Available in the **PTY** tab, **Tmux** full-screen terminal, and **Shell PTY** page:

| Row (portrait) | Keys |
|---|---|
| Row 1 | PREFIX (tmux only) · CTRL · SHIFT · ALT · ESC · TAB · HOME · END · DEL |
| Row 2 | ← ↑ ↓ → · ` · \| · RET |

- Modifier keys (CTRL/SHIFT/ALT) stack independently; tapping a letter or arrow while a modifier is active sends the correct xterm escape sequence and clears the modifier
- Long-press any arrow key for continuous repeat
- Landscape: all keys on a single row
- PREFIX button (Tmux only): one-shot — tap to send the configured prefix key immediately; long-press to change it
- Copy/paste support: long-press the terminal to select a word (xterm); the floating overlay shows COPY/DESELECT. Paste via the always-visible paste bar above the key row

## Project Layout

```
lib/
├── main.dart
├── models/
│   ├── app_state.dart               # ChangeNotifier: SSH, theme, current path, auto-reconnect
│   └── chat_message.dart
├── screens/
│   ├── home_screen.dart             # Bottom nav (Shell/Files/PTY/Claude/Tmux) + auto-connect
│   ├── connect_tab.dart             # SSH form, profiles, local tunnels
│   ├── terminal_tab.dart            # Chat-style shell
│   ├── pty_tab.dart                 # Persistent PTY shell tab
│   ├── tmux_tab.dart                # Tmux tree view + full xterm session
│   ├── claude_tab.dart              # Claude history sessions + Remote Control launcher
│   ├── file_edit_tab.dart           # Remote file editor
│   └── interactive_shell_page.dart  # Full-screen PTY pushed for interactive shell commands
├── services/
│   ├── ssh_service.dart             # dartssh2 wrapper (exec, shell, SFTP, keepalive, tunnels, persistent shell)
│   └── foreground_keepalive.dart    # flutter_foreground_task wrapper for background SSH
├── utils/
│   └── theme.dart                   # Light/dark TermiConnect theme
└── widgets/
    ├── connection_button.dart        # AppBar SSH status icon
    ├── theme_switch_button.dart      # AppBar light/dark/auto toggle
    ├── special_keys_bar.dart         # Shared PTY key bar (PTY, Tmux, Shell PTY)
    └── remote_path_picker.dart       # SFTP file/folder browser dialog
```

## Key Dependencies

| Package | Purpose |
|---|---|
| `dartssh2` | SSH client — exec, interactive shell, SFTP, local port forwarding |
| `xterm` (Termius fork) | Terminal emulator widget (PTY rendering, alt-buffer, light/dark themes) |
| `provider` | State management |
| `shared_preferences` | Persist SSH profiles, theme, tmux prefix key |
| `path_provider` | Local file paths |
| `google_fonts` | Space Grotesk font |
| `wakelock_plus` | Keep screen on during sessions |
| `flutter_foreground_task` | Android foreground service to keep SSH alive when backgrounded |

## Build & Run

```bash
cd server_chat
flutter pub get

# Linux desktop (for quick testing)
flutter run -d linux

# Android device
flutter run

# Release APK
flutter build apk --release
```

## Design System

Defined in `DESIGN.md`. Summary:
- Font: **Space Grotesk**
- Primary: `#0d33f2`
- Background Light: `#f5f6f8` / Dark: `#101322`
- Chat bubble radius: 12px | Input radius: 8px

## Known Limitations

- Claude Remote Control requires a claude.ai subscription login on the server and `tmux` installed
- Tmux terminal sizing requires the SSH handshake to complete after the first layout frame; initial render may briefly show default 80×25 before correct resize
- Large file edits load the entire file into memory
- No SSH host key verification (trusts all hosts)
- Local port tunnel `remoteHost` is always `localhost` on the remote side (sufficient for most use cases)
- Tmux pane copy-mode scroll: at the bottom (`[0/...]`), press `q` via the soft keyboard or ESC key to exit copy-mode manually
- Tmux pane zoom is **manual only** — toggled via the AppBar fullscreen icon, not automatic on entry/exit. This avoids race conditions between SSH commands across page transitions

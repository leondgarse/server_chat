# TermiConnect

A Flutter SSH client for Android/Linux with a chat-style UX for coding agent sessions, terminal commands, tmux, and remote file editing.

## Features

### Chat Tab
- Chat view of Claude Code, Codex and Antigravity sessions on the server: messages, Markdown replies, expandable tool cards
- Lists running sessions; past ones open from the Agent tab: "Open chat" to read, "Resume in chat" (or **Resume** in the chat) to continue them
- Send or queue messages and stop the current turn (the session must run inside tmux)
- Answer permission prompts and single-choice questions with buttons; "Open in tmux" for anything else

### PTY Tab
- Persistent full-screen `bash` shell using xterm terminal emulator
- Survives tab switches (keeps state via `AutomaticKeepAliveClientMixin`)
- Auto-starts on connect, auto-cd to the current working directory
- **Command suggestions**: as you type, matching commands from `~/.bash_history` appear as tappable chips above the key bar — tap to complete
- Special-keys bar for modifier combos and arrow keys
- Reconnect button when the shell session exits
- Tap a link (also in Tmux and Chat) to open it in the browser or copy it, even when it wraps over several lines

### Files Tab
- Load a remote file over SSH → edit in a text field → save back
- Path picker browses the remote filesystem via SFTP
- Path field automatically follows the shared current directory
- **Download to public Downloads folder**: files saved to `/storage/emulated/0/Download` on Android (visible to other apps), with fallback paths for other platforms

### Agent Tab
- Lists [Claude Code](https://github.com/anthropics/claude-code) (`~/.claude/projects/<encoded-path>/*.jsonl`) and **Antigravity CLI (`agy`)** (`~/.gemini/antigravity-cli/conversation_summaries.db`) history sessions for the current directory, newest first, with title, age, message count and size
- **Codex** history comes from `$CODEX_HOME/sessions` (default `~/.codex/sessions`). Choose **New → Codex** or **Resume Codex in tmux** to run `codex` or `codex resume <id>`. Attach to the pane for initial setup, approvals and the first prompt of a new session. CHAT can send and interrupt once a matching live pane is found. Shared daemon sessions need a unique matching pane title and directory. Unmatched sessions stay read-only.
- Tap an exited session → **Resume in chat**: runs `claude --resume <id>` or `agy --conversation <id>` in tmux (`chat-<id8>`) without Remote Control and opens it in CHAT
- Tap a session → **Start in Remote Control**: runs `claude --resume <id> --remote-control` (`crc-<id8>`) or `agy --conversation <id> --remote-control` (`arc-<id8>`) in a detached tmux session, so it keeps running after the app disconnects
- **New** starts a fresh `claude --remote-control [name]` or `agy --remote-control` session in the current directory
- Running RC sessions show an `RC` badge; open them to see the live pane output + session URL, attach the terminal (to answer trust / enable prompts), or stop them
- Settings: custom `claude`, `codex` and `agy` commands (alias / function / path). The optional `--dangerously-skip-permissions` applies only to Claude and agy.
- Folder picker for working directory; automatically follows the shared current path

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
- xterm terminal views (PTY, Tmux) use a matching light theme when in light mode

## Shared Current Directory

All editing/execution tabs share a single working-directory state (`AppState.currentPath`):
- **Files** — path field follows it automatically (unless a file is already open)
- **Agent** — lists history sessions of the current path (reloads when the path changes)

## Special Keys Bar

Available in the **PTY** tab and **Tmux** full-screen terminal:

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
│   ├── home_screen.dart             # Bottom nav (Files/PTY/Chat/Agent/Tmux) + auto-connect
│   ├── connect_tab.dart             # SSH form, profiles, local tunnels
│   ├── chat_tab.dart                # Chat view of Claude Code / Codex / agy sessions
│   ├── pty_tab.dart                 # Persistent PTY shell tab
│   ├── tmux_tab.dart                # Tmux tree view + full xterm session
│   ├── claude_tab.dart              # Agent history and tmux launcher
│   ├── file_edit_tab.dart           # Remote file editor
├── services/
│   ├── ssh_service.dart             # dartssh2 wrapper (exec, shell, SFTP, keepalive, tunnels, persistent shell)
│   └── foreground_keepalive.dart    # flutter_foreground_task wrapper for background SSH
├── utils/
│   └── theme.dart                   # Light/dark TermiConnect theme
└── widgets/
    ├── connection_button.dart        # AppBar SSH status icon
    ├── theme_switch_button.dart      # AppBar light/dark/auto toggle
    ├── special_keys_bar.dart         # Shared PTY key bar (PTY, Tmux)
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

- Codex history and chat require Python 3 on the SSH server. Live discovery uses /proc on Linux or lsof on macOS.
- Claude Remote Control requires a claude.ai subscription login on the server and `tmux` installed
- Tmux terminal sizing requires the SSH handshake to complete after the first layout frame; initial render may briefly show default 80×25 before correct resize
- Large file edits load the entire file into memory
- No SSH host key verification (trusts all hosts)
- Local port tunnel `remoteHost` is always `localhost` on the remote side (sufficient for most use cases)
- Tmux pane copy-mode scroll: at the bottom (`[0/...]`), press `q` via the soft keyboard or ESC key to exit copy-mode manually
- Tmux pane zoom is **manual only** — toggled via the AppBar fullscreen icon, not automatic on entry/exit. This avoids race conditions between SSH commands across page transitions

# TermiConnect — Android SSH Chat App

Flutter (Dart) app for SSH-based server interaction. Chat-style UX for Claude Code sessions, terminal commands, tmux, and file editing. Tested on Android and Linux desktop (`flutter run -d linux`).

## Project Layout

```
server_chat/              # Flutter app root (main codebase)
├── lib/
│   ├── main.dart
│   ├── models/
│   │   ├── app_state.dart          # ChangeNotifier: SSH state, theme mode, currentPath, auto-reconnect
│   │   └── chat_message.dart
│   ├── screens/
│   │   ├── home_screen.dart         # Bottom nav: Shell / Files / PTY / Claude / Tmux + auto-connect
│   │   ├── connect_tab.dart         # SSH form + saved profiles + local port tunnels
│   │   ├── terminal_tab.dart        # Chat-style shell commands
│   │   ├── pty_tab.dart             # Persistent PTY shell tab (xterm, AutomaticKeepAlive)
│   │   ├── tmux_tab.dart            # Tmux session tree + pane overview + xterm attach
│   │   ├── claude_tab.dart          # Claude history sessions → Remote Control (tmux)
│   │   ├── file_edit_tab.dart       # Remote file editor
│   │   └── interactive_shell_page.dart  # Full-screen xterm PTY pushed for interactive commands
│   ├── services/
│   │   ├── ssh_service.dart         # dartssh2 wrapper: exec, shell, SFTP, keepalive, port-forward, persistent shell
│   │   └── foreground_keepalive.dart # flutter_foreground_task wrapper for background SSH
│   ├── utils/
│   │   └── theme.dart               # Light/dark TermiConnect theme (Space Grotesk, #0d33f2)
│   └── widgets/
│       ├── connection_button.dart   # AppBar SSH status icon → ConnectTab
│       ├── theme_switch_button.dart # AppBar light/dark/system toggle (cycles, persisted)
│       ├── special_keys_bar.dart    # Shared PTY key bar for PTY, Tmux, Shell PTY pages
│       └── remote_path_picker.dart  # SFTP file browser dialog
├── pubspec.yaml
├── stitch.json                    # Stitch project ID
├── next-prompt.md                 # Stitch loop baton (current page task)
├── queue/                         # Stitch generated HTML/PNG staging
├── README.md                      # User-facing docs
└── DESIGN.md                      # Design system (Space Grotesk, #0d33f2, etc.)
```

## Key Dependencies

| Package | Purpose |
|---|---|
| `dartssh2` | SSH client (connect, exec, shell, SFTP, forwardLocal) |
| `xterm` (Termius fork) | Terminal emulator — `github.com/termius/xterm.dart` |
| `provider` | State management |
| `shared_preferences` | Persist SSH profiles, theme preference, tmux prefix key |
| `google_fonts` | Space Grotesk font |
| `path_provider` | Local file paths |
| `wakelock_plus` | Keep screen on during SSH sessions |

## Design System

- **Font:** Space Grotesk  |  **Primary:** `#0d33f2`
- **Background Light:** `#f5f6f8`  /  **Dark:** `#101322`
- **Border radius:** 12px chat bubbles, 8px inputs
- Full spec in `DESIGN.md` (Section 6 = Stitch prompt block)

## Architecture Notes

### Bottom nav tabs (home_screen.dart)
- Index 0: Shell (TerminalTab)
- Index 1: Files (FileEditTab)
- Index 2: PTY (PtyTab) — persistent xterm shell, starts on connect via `addPostFrameCallback`
- Index 3: Claude (ClaudeTab)
- Index 4: Tmux (TmuxTab)
- ConnectTab is NOT in the nav — accessed via ConnectionButton in every AppBar
- `_tryAutoConnect()` in `initState` reads `ssh_config.json` and connects automatically, including restoring local port tunnels
- **CRITICAL**: PtyTab uses a `_starting` bool (set synchronously before `await`) in addition to `_isRunning` to prevent multiple concurrent `startInteractiveShell()` calls during the connect/rebuild cycle. Without this, multiple shell channels open simultaneously, exhausting the server's SSH channel limit and causing `SSHChannelOpenError(2)` in Shell/Files tabs.

### Shared Current Directory
All three content tabs share `AppState.currentPath`:
- **Shell**: updated after every `cd` command via `state.setCurrentPath(newDir)`
- **Files**: `_syncCurrentPath()` in `build()` updates `_pathController.text` when `state.currentPath` changes, only if `_contentController.text.isEmpty` (no file open)
- **Claude**: `_syncCurrentPath()` updates the path field and reloads the session list whenever `state.currentPath` changes (and on connect)

### Theme
- `AppState._themeMode` (default `ThemeMode.system`), loaded from SharedPreferences key `theme_mode` at startup
- `AppState.setThemeMode(mode)` notifies listeners + persists
- `ServerChatApp` uses `context.watch<AppState>().themeMode` so `MaterialApp.themeMode` rebuilds instantly
- `ThemeSwitchButton` widget in every AppBar cycles: Light → Dark → System → Light

### Claude Tab
- Lists history sessions from `~/.claude/projects/<enc>/*.jsonl`, where `<enc>` = path with every non-alphanumeric char → `-` (tries `pwd -P` first, then the literal path)
- `_listScript()` is pure bash + grep (no python/jq): per file emits `@@S\tid\tmtime\tsize\tuserLines` then tagged fragments `@@T` customTitle, `@@A` aiTitle, `@@Y` summary, `@@L` lastPrompt, `@@U` first user content. Title priority: custom → ai → summary → first user prompt → last prompt
- Start RC: `tmux new-session -d -s crc-<id8> -c <path> "bash -l -i -c '<cmd> --resume <id> [--dangerously-skip-permissions] --remote-control; …; read _'"` via `executeCommandFast`. The trailing `read` keeps the pane open after claude exits so errors stay visible; "exited" is detected when the pane's foreground command is a bare shell
- New session: tmux name `crc-new-<base36 ms>`, `--remote-control '<name>'`
- Running RC sessions are found via `tmux list-panes -a` filtered by the `crc-` prefix; ones not matching a listed history entry go in an "Active Remote Control" section
- `_PeekDialog`: polls `tmux capture-pane -p -J -S -300` every 2s, extracts the `https://claude.ai/code/…` URL if printed; "Attach" pushes `TmuxSessionPage` (needed to answer first-run trust / enable-RC prompts)
- Stop: `C-c` ×2 then `tmux kill-session`
- SharedPreferences: `claude_cmd` (alias/function/path), `claude_rc_skip_perms`

### Tmux Tab
- One-shot query: `tmux list-panes -a -F "...#{pane_left}|||#{pane_top}"` — 14 fields per line including `#{window_zoomed_flag}`
- `_PaneData` has `left`, `top`, `width`, `height` for spatial layout
- `_PaneLayoutOverview` widget: scaled `Stack` of tappable rectangles showing exact pane positions
  - Minimum rendered pane height: `max(proportional, maxBottom*22/minPaneRows)` so numbers always fit
- **Window-only entry**: pane-entering mode was removed. The page constructor takes `initialPaneIdToFocus` (a one-shot `select-pane` after attach) instead of the old `initialPaneId` (which pinned the page to that pane). Tapping a pane in the overview navigates to its window and focuses the pane once; from then on tmux's own focus is authoritative.
- **Session-tree expansion persistence**: `_TmuxTabState._expandedSessions` is a `Set<String>` of session names whose tree tiles are expanded. Survives tab switches (`AutomaticKeepAliveClientMixin`) and app restarts (SharedPreferences key `tmux_expanded_sessions`). `_SessionTreeTile` accepts `initiallyExpanded` + `onExpandedChanged` callback so child state stays in sync with parent.
- AppBar title is just `widget.sessionName` — no breadcrumb. The old `_breadcrumbItem`/`_breadcrumbSeparator`/`_showWindowSelector`/`_showPaneSelector`/`_switchToWindow`/`_switchToPane` helpers were removed when pane-entering mode was deleted.
- **Manual zoom strategy** (`_isZoomed`, `_toggleZoom`, `_refreshZoomState`): pane zoom is NOT applied automatically on entry/exit. Users tap a fullscreen icon in the AppBar to toggle `tmux resize-pane -Z` on the currently-focused pane. This avoids the dispose-vs-`_startSession` SSH races that historically caused alternation between zoomed/unzoomed across re-entries.
- `_resolveActivePaneId()`: always queries tmux fresh via `display-message -p -t '$winTarget' '#{pane_id}'` so the zoom button targets the user's CURRENT focus, not the pane that was active when the page first loaded. No `widget.initialPaneId` fallback (it's gone).
- `_loadWindowPaneData()` always overwrites `_activePaneId` from tmux's active pane (not `??=`), so focus changes inside tmux are picked up.
- `_startSession()`: after 600ms delay, optionally runs `tmux select-pane -t initialPaneIdToFocus` (one-shot, only if specified) then `_refreshZoomState()`. NO automatic zoom command.
- `dispose()`: closes session ONLY — no tmux work, no fire-and-forget unzoom (which used to race with the next page's startup).
- Landscape fullscreen: `SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky)`, AppBar hidden
- Pinch-to-zoom (font sizing): raw `Listener` with `_pointers` map (bypasses gesture arena)
- `_sendKey` / `_sendModified`: xterm modifier table — code = 1 + Shift(1) + Alt(2) + Ctrl(4)
- Auto-load trigger in `build()`: fires `_loadSessions()` when `state.isConnected && _sessions.isEmpty && !_loading && _error == null`
- **Scroll**: scrolling goes through `_tmuxScroll()` via SSH copy-mode commands. xterm `ScrollController.jumpTo()` does NOT work for tmux because tmux always uses the alt-screen buffer — xterm replaces the normal Scrollable with `InfiniteScrollView` in alt-buffer mode, making pixel-based scroll a no-op.
- `_tmuxScroll(lines)`: `lines > 0` = scroll-up (see older content). Enters copy-mode if not already in it. On scroll-down, checks `#{scroll_position}` and auto-exits copy-mode at 0. Sends `tmux send-keys -X scroll-up/down`. `_scrollTargetPaneId` is set on touch-down via `_paneIdAtPixel(pos, size)` so single-finger drag scrolls the pane under the finger, not just the active one.
- `_exitCopyMode()`: sends `q` via `_session.stdin` (the attached PTY client) — tmux receives it directly, NOT via `executeCommandPersistent`.
- `_sendKeyWithCopyMode`: in copy-mode, Up/Down continue scrolling; any other key exits copy-mode first; Escape exits without forwarding.
- **Copy-text sheet** (`_showCaptureSheet` + `_CaptureSheet` widget): long-press the terminal OR tap the AppBar copy icon to capture pane content via `tmux capture-pane -p -J -S -2000 -t target`. Renders inside a `DraggableScrollableSheet` with native Android `SelectableText` (selection handles + system COPY menu). Auto-refreshes every 1500ms via `Timer.periodic`, auto-scrolls to bottom unless the user has scrolled away (within 50px = follow). Has pause/play, jump-to-bottom, copy-all, close buttons.
- Capture sheet target: always `${session}:${windowIndex}` (or `${session}` if no window index) — let `capture-pane` pick that window's active pane. This follows tmux's own focus changes (mouse, prefix+arrow) without us tracking them.
- Attach command always includes `select-window -t ${session}:${windowIndex}` when known, so the attached client lands on the correct window.
- PREFIX key in `SpecialKeysBar`: one-shot (tap sends immediately), NOT a sticky modifier. Long-press opens editor dialog. Stored in SharedPreferences key `tmux_prefix`.

### Persistent Shell (`SSHService.executeCommandPersistent`)
- Long-lived `bash` channel reused across many short commands. Avoids SSH channel open/close overhead — measurably faster for tmux polling (`_loadWindowPaneData`, capture-pane refresh at 1.5s, `_resolveActivePaneId`, `_refreshZoomState`, `_toggleZoom`).
- Each command is wrapped: `{ <user cmd>\n} 2>/dev/null; printf '\001E<id>\001'`. The `\x01E<seq>\x01` end-marker is rare in normal output and includes a per-command id so a stale tail can't be mistaken for the current marker.
- Commands serialised via `_persistentLock` future-chain (one shell, one stdout — no concurrency).
- 30s `pending.future.timeout` per command. On timeout or channel error, `_resetPersistent()` tears down the shell and the next call lazily reopens a fresh one.
- Falls back to `executeCommandFast` automatically on any failure for THAT call. Cleanup wired into `disconnect()` and `_handleUnexpectedDisconnect()`.

### Foreground Service (`lib/services/foreground_keepalive.dart`)
- Wraps `flutter_foreground_task` to elevate the app's process priority while connected — without it, Android can kill the process when backgrounded under memory pressure or aggressive battery savers, causing silent disconnects mid-interaction.
- `ForegroundKeepalive.init()`: idempotent, called from `main()` before `runApp` so `initCommunicationPort` runs early. `MaterialApp` is wrapped in `WithForegroundTask`.
- `ForegroundKeepalive.start({host, username})`: requests `POST_NOTIFICATIONS` permission on Android 13+, then starts a foreground service with a low-priority persistent notification "Connected to user@host". Idempotent — calls `updateService` if already running.
- `ForegroundKeepalive.stop()`: stops the service; safe if it was never started.
- Wired into `AppState.connect` (start), `AppState.disconnect` (stop), and `AppState._scheduleReconnect` (stop after `_maxReconnectAttempts` give up).
- `_NoopTaskHandler`: the service does no actual work — it exists purely to keep the process alive. Required `@pragma('vm:entry-point')` top-level entrypoint.
- AndroidManifest declares `FOREGROUND_SERVICE_DATA_SYNC` permission (closest semantic match for "keep an SSH session alive") and `<service android:foregroundServiceType="dataSync">`.

### Special Keys Bar (shared widget)
`lib/widgets/special_keys_bar.dart` — used by `PtyTab`, `TmuxSessionPage`, and `InteractiveShellPage`.
- `onKey` callback receives bare key names or modifier-prefixed strings (`'C-a'`, `'CS-Up'`)
- **Portrait**: Row 1 = PREFIX (optional) · CTRL · SHIFT · ALT · ESC · TAB · HOME · END · DEL; Row 2 = ← ↑ ↓ → · `` ` `` · `|` · RET (RET is `Expanded` to fill remaining space; backtick + pipe are fixed-width 36px `_FixedKeyBtn`s)
- **Landscape**: single row with all buttons (including backtick and pipe)
- Modifier keys (CTRL/SHIFT/ALT): sticky toggles — when active, hidden capture TextField takes focus so next soft-keyboard character is sent with the modifier applied
- PREFIX button: one-shot (sends `onKey(prefix)` immediately on tap); long-press opens edit dialog. No `_prefixArmed` state — it is NOT a combining modifier.
- Arrow buttons (`_ArrowBtn`): `StatefulWidget` with `Timer.periodic(80ms)` on long-press for continuous repeat
- Fully theme-adaptive: `isDark` check in each button widget; dark = `grey.shade800/900`, light = `grey.shade200/300`
- For single printable chars (backtick, pipe), receivers' `_sendKey` default case forwards `utf8.encode(key)` to `session.stdin`

### Local Port Tunnels
- Stored as `tunnels: "localPort:localhost:remotePort\n..."` in `ssh_config.json` and profiles
- `SSHService._setupLocalForwards(tunnels)`: binds `ServerSocket` on `127.0.0.1:localPort` per entry
- Each accepted TCP connection → `_client.forwardLocal(remoteHost, remotePort)` → bidirectional pipe
- `_closeLocalForwards()` called on both `disconnect()` and `_handleUnexpectedDisconnect()`
- ConnectTab UI: dynamic list of `localPort → remotePort` rows with + Add / × remove; remote host always `localhost`

### Jump Host (ProxyJump)
- Optional bastion for reaching inner servers that aren't publicly exposed (like `ssh -J`)
- `SSHService.connect(jump: SSHJumpHost(...))`: `_openViaJump()` authenticates to the bastion (`_jumpClient`), then `forwardLocal(targetHost, targetPort)` → the returned `SSHForwardChannel` (implements `SSHSocket`) is the transport for the real `SSHClient`. All tabs, SFTP and tunnels then act on the inner server
- `_jumpClient` is closed on `disconnect()`, `_handleUnexpectedDisconnect()` and connect failure; a dropped bastion closes the channel, which fires the inner client's `done`
- Config keys (ssh_config.json + profiles, all strings): `jump` (`'1'`/`'0'`), `jumpHost`, `jumpPort`, `jumpUser` (empty → target user), `jumpPass`, `jumpKey` (both empty → reuse target's pass/key)
- `AppState.connectFromConfig(map)` is the single entry point used by ConnectTab, `_tryAutoConnect()` and auto-reconnect; `AppState.jumpLabel` shows "via user@bastion" in the Connect banner

### SSH Service (`ssh_service.dart`)
- Keepalive: protocol-level (`keepAliveInterval: 20s`) only. Secondary `Timer.periodic(30s)` checks `isConnected` locally — does NOT open SSH channels (avoids channel slot exhaustion).
- Home dir cached at connect via `executeCommandFast('echo $HOME')` — NOT `_client!.run()`. `run()` has a dartssh2 bug where it does not close the SSH channel after completion, leaving a slot permanently occupied. `executeCommandFast` properly awaits channel close via stream `onDone`.
- `resolvePath()` expands `~` to actual home dir (cached after connect)
- `startInteractiveShell({termType, width, height})` — PTY shell for PTY tab, Tmux, and InteractiveShellPage
- `startRawSession(command)` — `bash -l -s` + PATH-fix subshell + stdin write + EOF (for Claude)
- `executeCommand(cmd)` — `bash -l -i -c` with stdout/stderr separation; filters bash startup warnings
- `executeCommandFast(cmd)` — `bash -c` (no login/interactive); faster, for tmux control and home dir detection
- `executeCommandPersistent(cmd)` — long-lived bash channel, marker-delimited, serialised. See "Persistent Shell" section. Used by tmux hot paths.
- `cancelCommand()` — closes `_activeCommand` session (Shell stop button)

### Connect Tab
- Profiles stored in SharedPreferences key `ssh_profiles` as JSON map
- Last-used connection stored in `getApplicationDocumentsDirectory()/ssh_config.json`
- Tunnel rows: `List<_TunnelRow>` (each has `local`/`remote` TextEditingController); serialised by `_tunnelsString` getter

### PTY Tab (`pty_tab.dart`)
- Persistent full-screen xterm shell in the bottom nav; survives tab switches via `AutomaticKeepAliveClientMixin`
- `_startSession()` uses both `_isRunning` AND `_starting` (set synchronously before the first `await`) to prevent concurrent calls during the multi-rebuild connect cycle
- Auto-starts when `state.isConnected && !_isRunning && !_exited` in `build()` via `addPostFrameCallback`
- `runCommand(String cmd)` — public method (called via GlobalKey or directly) to send a command to the running session
- **Command suggestions**: `_trackInput(data)` intercepts `_terminal.onOutput` to maintain `_inputBuffer` (handles printable chars, backspace, Enter/Ctrl-C/Escape). After 300ms debounce, `_fetchSuggestions(prefix)` runs `grep -F '<prefix>' ~/.bash_history` via `executeCommandFast` (separate SSH channel, not the PTY). Results shown in `_SuggestionBar` — a 36px horizontal chip row between the terminal and `SpecialKeysBar`. Tapping a chip calls `_applySuggestion`: sends backspaces to clear the current input, then types the full command.
- **Copy/paste**: `_copySelection()` reads `_terminalController.selection` (xterm `BufferRange`), calls `_terminal.buffer.getText(selection)`, copies to system clipboard, clears selection. A `ListenableBuilder` on `_terminalController` shows a floating Copy/Deselect overlay whenever the user has long-pressed a word in the terminal. `_pasteFromClipboard()` reads `Clipboard.getData('text/plain')` and writes to `_session.stdin`. A `_PasteBar` (always-visible) sits above the suggestion bar.

### Files Tab (`file_edit_tab.dart`)
- SFTP-based open/save of remote files; path field auto-syncs with `AppState.currentPath` when no file is open
- **Download path resolution**: checks `/storage/emulated/0/Download` first (Android public Downloads, visible to other apps); falls back to `getDownloadsDirectory()` then `getApplicationDocumentsDirectory()`. The platform-default path returns the app-private sandbox on Android which is invisible to file managers, so the public path is preferred.

### Interactive Shell Page (`interactive_shell_page.dart`)
- Full-screen xterm PTY pushed onto the navigator stack from Shell tab when an interactive command is detected
- Each invocation creates its own SSH shell session — completely isolated from the persistent PTY tab
- No input box or history controls — interaction is entirely via the xterm terminal + `SpecialKeysBar`
- Title shows `command [exited]` when the session ends
- `_sendKey(String)` + `_sendModified(...)` translate `SpecialKeysBar` key names to raw byte sequences

## Build & Run

```bash
flutter pub get
flutter run -d linux              # Linux desktop testing
flutter run                       # Android device
flutter build apk --release       # Release APK
```

## Stitch Workflow

Skills: `stitch-loop`, `design-md`, `enhance-prompt` in `~/.claude/skills/`

1. Edit `next-prompt.md` (YAML frontmatter: `page: <name>`)
2. Include design block from `DESIGN.md` Section 6
3. Run `/stitch-loop`

## MCP Servers

- **dart-mcp-server**: configured in `/home/leondgarse/workspace/mobile_coder/.mcp.json`
- **StitchMCP**: `~/.gemini/antigravity/mcp_config.json`

# currentDate
Today's date is 2026-03-21.

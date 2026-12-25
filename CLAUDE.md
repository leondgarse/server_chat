# TermiConnect — Android SSH Chat App

Flutter (Dart) app for SSH-based server interaction. Chat-style UX for Claude Code sessions, terminal commands, tmux, and file editing. Tested on Android and Linux desktop (`flutter run -d linux`).

## Project Layout

```
server_chat/              # Flutter app root (main codebase)
├── lib/
│   ├── main.dart
│   ├── models/
│   │   ├── app_state.dart          # ChangeNotifier: SSH state, theme mode, currentPath, auto-reconnect
│   │   ├── agent_prompt.dart        # Terminal dialog → question + options (pure Dart, unit tested)
│   │   └── agent_transcript.dart    # Session .jsonl → chat items (pure Dart, unit tested)
│   ├── screens/
│   │   ├── home_screen.dart         # Bottom nav: Files / PTY / Chat / Agent / Tmux + auto-connect
│   │   ├── connect_tab.dart         # SSH form + saved profiles + local port tunnels
│   │   ├── chat_tab.dart            # Chat view of Claude Code / agy sessions
│   │   ├── pty_tab.dart             # Persistent PTY shell tab (xterm, AutomaticKeepAlive)
│   │   ├── tmux_tab.dart            # Tmux session tree + pane overview + xterm attach
│   │   ├── claude_tab.dart          # Agent (Claude / Antigravity) history sessions → Remote Control (tmux)
│   │   └── file_edit_tab.dart       # Remote file editor
│   ├── services/
│   │   ├── ssh_service.dart         # dartssh2 wrapper: exec, shell, SFTP, keepalive, port-forward, persistent shell
│   │   ├── agent_chat_service.dart  # Shell scripts behind Chat: list / poll / send / stop
│   │   ├── agent_launcher.dart      # Starts / resumes agents in tmux (Agent + Chat)
│   │   └── foreground_keepalive.dart # flutter_foreground_task wrapper for background SSH
│   ├── utils/
│   │   └── theme.dart               # Light/dark TermiConnect theme (Space Grotesk, #0d33f2)
│   └── widgets/
│       ├── connection_button.dart   # AppBar SSH status icon → ConnectTab
│       ├── theme_switch_button.dart # AppBar light/dark/system toggle (cycles, persisted)
│       ├── special_keys_bar.dart    # Shared PTY key bar for PTY and Tmux pages
│       ├── terminal_link_tap.dart   # Tap a URL in PTY / Tmux → link_sheet.dart (Open / Copy)
│       ├── remote_path_picker.dart  # SFTP file browser dialog
│       └── remote_dir_tree.dart     # Lazy SFTP folder tree (Files tab left panel)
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
| `flutter_markdown_plus` | Markdown replies in the Chat tab |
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
- Index 0: Chat (ChatTab)
- Index 1: Files (FileEditTab)
- Index 2: PTY (PtyTab) — persistent xterm shell, starts on connect via `addPostFrameCallback`
- Index 3: Agent (ClaudeTab)
- Index 4: Tmux (TmuxTab)
- ConnectTab is NOT in the nav — accessed via ConnectionButton in every AppBar
- `_tryAutoConnect()` in `initState` reads `ssh_config.json` and connects automatically, including restoring local port tunnels
- **CRITICAL**: PtyTab uses a `_starting` bool (set synchronously before `await`) in addition to `_isRunning` to prevent multiple concurrent `startInteractiveShell()` calls during the connect/rebuild cycle. Without this, multiple shell channels open simultaneously, exhausting the server's SSH channel limit and causing `SSHChannelOpenError(2)` in other tabs.

### Links
- `TerminalLinkTap` wraps the PTY and Tmux `TerminalView`s and works on raw pointers: the pinned xterm accepts `onTapUp` but never calls it. `urlAt()` (`lib/utils/terminal_links.dart`) rejoins URLs broken over rows, including ones broken with real newlines (Claude's login URL, tmux), and stays inside the tapped tmux pane
- A link never opens from the tap itself: `showLinkSheet` shows the full URL with Open / Copy (also used for Chat links)

### Shared Current Directory
The Files and Agent tabs share `AppState.currentPath`:
- **Files**: `_syncCurrentPath()` in `build()` updates `_pathController.text` when `state.currentPath` changes, only if `_contentController.text.isEmpty` (no file open)
- **Claude**: `_syncCurrentPath()` updates the path field and reloads the session list whenever `state.currentPath` changes (and on connect)

### Theme
- `AppState._themeMode` (default `ThemeMode.system`), loaded from SharedPreferences key `theme_mode` at startup
- `AppState.setThemeMode(mode)` notifies listeners + persists
- `ServerChatApp` uses `context.watch<AppState>().themeMode` so `MaterialApp.themeMode` rebuilds instantly
- `ThemeSwitchButton` widget in every AppBar cycles: Light → Dark → System → Light

### Chat Tab (`chat_tab.dart`, `agent_chat_service.dart`, `agent_transcript.dart`)
- Claude Code and Antigravity (agy). Reads the session file, types into the tmux pane that hosts the process. Replies appear per finished block, there is no token streaming
- `poll()` returns the process state + whole lines appended after a byte offset (1s busy, 2.5s idle, only while the tab is visible). Irrelevant records, inline images and signatures are stripped on the server
- Status comes from `~/.claude/sessions/<pid>.json`: `idle` / `busy` / `waiting` (+ `waitingFor`). **A pending permission prompt is NOT in the transcript**, only `waiting`
- **Never send Enter while `waiting`**: it accepts the highlighted answer ("1. Yes"). `send()` re-checks pid start time, session id, pane ancestry and status on the server, and the status once more between paste and Enter
- **Prompt buttons** (`agent_prompt.dart`): while `waiting`, `poll()` also returns the screen below the last full-width rule (`dialog()`). Both agents draw rule, request, options numbered from 1, and a digit key picks at once. `answer()` compares the dialog on the server with the one shown before pressing the key; buttons stay locked 700ms after a prompt changes. Multi-select, free-text, or a dialog whose top rule scrolled off → "Open in tmux"
- tmux output is read with `tmux -u`: SSH commands often have no UTF-8 locale. Test scripts with an empty environment and the system python
- `stop()` = Escape, then `C-u` ×60: an early interrupt puts the prompt back into Claude's input box, where the next message would be appended to it. A queued message may start right after the Escape
- `/clear` / `/resume` in the terminal changes the pid's `sessionId`; the tab follows it
- **agy** (needs python3 on the server): transcript = `brain/<cid>/.system_generated/logs/transcript_full.jsonl` (`transcript.jsonl` has cut-off fields); results carry no call id and follow their calls in order. pid ↔ conversation = open `presence/<cid>.lock` (`/proc/*/fd`, else `lsof -c agy`)
- **agy status**: `conversation_summaries.db` `status`, but starting another agy blanks that column for all rows until their next turn → fall back to the last row of `steps` in `conversations/<cid>.db`. Permission prompt or question = a `steps` row with `status = 9`; that DB is closed while waiting, so without a `-wal` file it is opened with `immutable=1`. Undocumented (seen in agy 1.6.1), so `send()` also requires the input box on screen (`box()`: a `>` line between two full-width rules with ≤3 lines below; permission prompts replace it, pickers open a panel below it). A second Escape opens agy's rewind picker, so `stop()` sends one
- Scripts must work on Linux and macOS (`/proc` or `ps -o lstart=` in UTC for `procStart`) and run in a subshell so `exit` is safe
- Opened from Agent via `AppState.openChat(id, title, {provider, path, resume})`; the tab index lives in `AppState.homeTab`
- **Resume** (`_resume()`, banner button or `resume: true` from Agent): lists running agents first (never a second copy), then `startAgentWindow()` without `--remote-control` in window `chat-<id8>` (codex: `codex-<id>`). Claude's folder comes from the session file (`claudeFolder`), else the path passed by Agent. A resumed Claude that shows a startup dialog (folder trust) has no `~/.claude/sessions` entry yet, so after 15s the banner points to tmux; agy reports `idle` during its trust question, but `send()` refuses because `box()` fails

### Agent Tab (`claude_tab.dart`)
- Lists history sessions from `~/.claude/projects/<enc>/*.jsonl` (where `<enc>` = path with every non-alphanumeric char → `-`) AND Antigravity CLI (`agy`) sessions from `~/.gemini/antigravity-cli/` (`conversation_summaries.db`, `history.jsonl`, and live `/proc/<pid>/cwd` via `presence/<cid>.lock`) matching the directory
- **Symlinked `$HOME` handling (CRITICAL)**: On servers where `/home/<user>` is a symlink to `/mnt/data/<user>`, `$HOME` / `conversation_summaries.db` / `history.jsonl` often store `/home/<user>/...` while `pwd -P`, `/proc/<pid>/cwd`, `tmux`, and `~/.claude/projects/<enc>` use `/mnt/data/<user>/...`. Always resolve and compare both the literal path (`$P`) and canonical realpath (`pwd -P` / `os.path.realpath`) on both query and stored paths.
- `_listScript(path, limit)` emits `@@N\tprovider\ttotal`, `@@R\tid\tpid\tpaneHint\tstatus\tprovider\tancestorPids` (live processes), `@@S\tid\tmtime\tsize\tuserLines\tprovider` (`claude` or `agy`) then tagged fragments `@@T` customTitle, `@@A` aiTitle, `@@Y` summary, `@@L` lastPrompt, `@@U` first user content. Title priority: custom → ai → summary → first user prompt → last prompt
- **Collapsed list**: initial load fetches `_collapsedFetch` (8) per provider and shows the newest `_collapsedCount` (5) per section (plus any with a live/RC process). "Show all (N)" sets `_showAll` and reloads with `_expandedFetch` (100); reset when the path changes
- **Live detection**: Claude writes `~/.claude/sessions/<pid>.json` (`sessionId`, `cwd`, `procStart`, `status`, `tmux: "sess:@win.%pane"`). The script keeps entries whose `procStart` equals `/proc/<pid>/stat` starttime (guards pid reuse) and whose cwd matches `$P`/`$R`. agy live = presence lock pids. Pane = recorded `%N` if it exists in `tmux list-panes -a`, else the first ancestor pid that is a `#{pane_pid}`
- Long-press / sheet on a card whose Claude is live in a tmux pane (not one of our RC windows) → `_sendRc`: `tmux send-keys -t %N -l /rc` + Enter (confirm first if `status == busy`), then peek that pane. Live outside tmux → can only start a second copy (warned). Live ones without a card appear under "Running here"
- When any `agy` sessions exist in the directory, an `Antigravity (N)` section appears below the Claude sessions with an `AGY` badge on each card
- Launching is shared with Chat in `lib/services/agent_launcher.dart` (`AgentCommands` builds the CLI line from the settings, `startAgentWindow` the tmux window; a window whose agent exited, i.e. sits at "press Enter to close", is replaced)
- Start RC: a window named `<crc|arc>-<id8>` in the shared tmux session `agent-rc` (`_rcSession`; `new-session` if absent else `new-window -d -P -F '#{window_id}'`, automatic-rename/allow-rename off). Targets afterwards use the window id `@N`; stop = `C-c` ×2 + `kill-window`. Legacy standalone `crc-*`/`arc-*` sessions are still recognised (target = session, stop = `kill-session`). Pane command: `"bash -l -i -c 'export PATH=\$HOME/.local/bin:\$PATH; <cmd> <--resume|--conversation> <id> [--dangerously-skip-permissions] --remote-control; …; read _'"` via `executeCommandFast`. The trailing `read` keeps the pane open after exit so errors stay visible; "exited" is detected when the pane's foreground command is a bare shell
- New session: window name `<crc|arc>-new-<base36 ms>` in `agent-rc`, supports choosing Claude (`--remote-control '<name>'`) or Antigravity (`agy --remote-control`)
- Running RC windows are found via `tmux list-panes -a` (`agent-rc` windows with `crc-`/`arc-` names, or legacy sessions with those prefixes); ones not matching a listed history entry go in an "Active Remote Control" section
- `_PeekDialog`: polls `tmux capture-pane -p -J -S -300` every 2s, extracts the `https://claude.ai/code/…` (or antigravity) URL if printed; "Attach" pushes `TmuxSessionPage` (needed to answer first-run trust / enable-RC prompts)
- SharedPreferences: `claude_cmd` (alias/function/path), `agy_cmd` (alias/function/path), `claude_rc_skip_perms`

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
- `_loadWindowPaneData()` must use `list-panes -s -t '=<session>'`: `-a` lists EVERY session and ignores `-t`, so with a second session (e.g. `agent-rc`) window indexes collide and zoom/copy target a window in the other session
- `_startSession()`: after 600ms delay, optionally runs `tmux select-pane -t initialPaneIdToFocus` (one-shot, only if specified) then `_refreshZoomState()`. NO automatic zoom command.
- `dispose()`: closes session ONLY — no tmux work, no fire-and-forget unzoom (which used to race with the next page's startup).
- Landscape fullscreen: `SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky)`, AppBar hidden
- Pinch-to-zoom (font sizing): raw `Listener` with `_pointers` map (bypasses gesture arena)
- `_sendKey` / `_sendModified`: xterm modifier table — code = 1 + Shift(1) + Alt(2) + Ctrl(4)
- Auto-load trigger in `build()`: fires `_loadSessions()` when `state.isConnected && _sessions.isEmpty && !_loading && _error == null`
- **Scroll**: scrolling goes through `_tmuxScroll()` via SSH copy-mode commands. xterm `ScrollController.jumpTo()` does NOT work for tmux because tmux always uses the alt-screen buffer — xterm replaces the normal Scrollable with `InfiniteScrollView` in alt-buffer mode, making pixel-based scroll a no-op.
- `_tmuxScroll(lines)`: `lines > 0` = scroll-up (see older content). Enters copy-mode if not already in it. On scroll-down, checks `#{scroll_position}` and auto-exits copy-mode at 0. Sends `tmux send-keys -X scroll-up/down`. `_scrollTargetPaneId` is set on touch-down via `_paneIdAtPixel(pos, size)` so single-finger drag scrolls the pane under the finger, not just the active one.
- **Full-screen apps with mouse reporting (Claude Code)**: they draw on the alt screen and keep their own scrollback, so tmux copy-mode only shows what was printed before they started. `_tmuxScroll` first checks `#{pane_in_mode} #{alternate_on} #{mouse_sgr_flag}` in the same persistent-shell round trip; if not in copy-mode + alt screen + SGR mouse, it sends SGR wheel events (`send-keys -l` of `ESC[<64|65;x;yM` at the pane centre) instead, prints `APP w h`, and caches the pane (`_appScrollTarget`, valid 1.5s since last use) so the rest of the gesture sends one wheel event per 3 lines with no detection. Otherwise prints `COPY <scroll_position>` and copy-mode is used as before (`_inCopyMode` is set from that reply). The long-press capture sheet is unchanged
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
- Falls back to `executeCommandFast` automatically on any failure for THAT call.
- **PATH**: plain `bash` (persistent + `executeCommandFast`) only gets sshd's minimal PATH, so both get `_pathFix` (appends `/opt/homebrew/bin:/usr/local/bin:~/.local/bin:~/bin`). Without it, on macOS/Homebrew or `~/.local/bin` tmux, zoom/copy sheet/scroll silently do nothing while the session list (login shell) still works Cleanup wired into `disconnect()` and `_handleUnexpectedDisconnect()`.

### Foreground Service (`lib/services/foreground_keepalive.dart`)
- Wraps `flutter_foreground_task` to elevate the app's process priority while connected — without it, Android can kill the process when backgrounded under memory pressure or aggressive battery savers, causing silent disconnects mid-interaction.
- `ForegroundKeepalive.init()`: idempotent, called from `main()` before `runApp` so `initCommunicationPort` runs early. `MaterialApp` is wrapped in `WithForegroundTask`.
- `ForegroundKeepalive.start({host, username})`: requests `POST_NOTIFICATIONS` permission on Android 13+, then starts a foreground service with a low-priority persistent notification "Connected to user@host". Idempotent — calls `updateService` if already running.
- `ForegroundKeepalive.stop()`: stops the service; safe if it was never started.
- Wired into `AppState.connect` (start), `AppState.disconnect` (stop), and `AppState._scheduleReconnect` (stop after `_maxReconnectAttempts` give up).
- `_NoopTaskHandler`: the service does no actual work — it exists purely to keep the process alive. Required `@pragma('vm:entry-point')` top-level entrypoint.
- AndroidManifest: `FOREGROUND_SERVICE_SPECIAL_USE` + `<service android:foregroundServiceType="specialUse">` with a `PROPERTY_SPECIAL_USE_FGS_SUBTYPE` reason (Play Console needs a matching declaration). NOT `dataSync`: on Android 15+ (targetSdk 35+) dataSync services are stopped after 6h per 24h. The plugin uses the manifest type when `startService` gets no `serviceTypes`
- Main remaining purpose: local port tunnels used from other apps (phone browser → `localhost:<port>`) while TermiConnect is in the background
- **ColorOS / OEM freezer**: verified on a OnePlus (ColorOS, Android 16) — `OplusHansManager` freezes the process ~10s after screen-off (`freeze uid … scene: LcdOff`) despite the foreground service; keepalives stop and a GCP-fronted server dropped the idle TCP after ~10 min (`Software caused connection abort`). Only "Allow background activity" (App info → Battery) prevents it
- **Battery hint** (Connect tab, orange card): shown while `PowerManager.isIgnoringBatteryOptimizations` is false (`AppState.showBatteryHint`, re-checked on app resume via `WidgetsBindingObserver`); "Open settings" → native `openAppSettings` (`ACTION_APPLICATION_DETAILS_SETTINGS`); dismiss persisted as `battery_hint_dismissed`. `REQUEST_IGNORE_BATTERY_OPTIMIZATIONS` (direct exemption dialog) was removed — Play restricts it

### Special Keys Bar (shared widget)
`lib/widgets/special_keys_bar.dart` — used by `PtyTab` and `TmuxSessionPage`.
- `onKey` callback receives bare key names or modifier-prefixed strings (`'C-a'`, `'CS-Up'`)
- **Portrait**: Row 1 = PREFIX (optional) · CTRL · SHIFT · ALT · ESC · TAB · HOME · END · DEL; Row 2 = ← ↑ ↓ → · `` ` `` · `|` · `-` · RET (RET is `Expanded` to fill remaining space; backtick, pipe + dash are fixed-width 36px `_FixedKeyBtn`s)
- **Landscape**: single row with all buttons (including backtick, pipe and dash)
- Modifier keys (CTRL/SHIFT/ALT): sticky toggles — when active, hidden capture TextField takes focus so next soft-keyboard character is sent with the modifier applied
- PREFIX button: one-shot (sends `onKey(prefix)` immediately on tap); long-press opens edit dialog. No `_prefixArmed` state — it is NOT a combining modifier.
- Arrow buttons (`_ArrowBtn`): `StatefulWidget` with `Timer.periodic(80ms)` on long-press for continuous repeat
- Fully theme-adaptive: `isDark` check in each button widget; dark = `grey.shade800/900`, light = `grey.shade200/300`
- For single printable chars (backtick, pipe, dash), receivers' `_sendKey` default case forwards `utf8.encode(key)` to `session.stdin`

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
- Hop order is phone → jump host → target, so the target fields hold the INNER server (address as seen from the bastion). Filling them the other way round makes the phone dial the private IP directly. `_looksReversed` (jump host private/`.local`, target public) shows a warning with a **Swap** button; `_swapJump()` exchanges host/port/user/pass/key (filling an empty jump user/credentials from the target first)
- Timeouts: TCP 15s (`_tcpTimeout`, also for the bastion's `forwardLocal`), login 25s (`_authTimeout`) so bad settings error instead of hanging on CONNECTING
- `AppState.connectFromConfig(map)` is the single entry point used by ConnectTab, `_tryAutoConnect()` and auto-reconnect; `AppState.jumpLabel` shows "via user@bastion" in the Connect banner

### Switching servers while connected
- `SSHService.connect()` calls `disconnect()` first if a client/jump client exists (old client, persistent shell and tunnel ports would otherwise leak, and tunnels couldn't rebind). `AppState.connect()` also disconnects first; `disconnect()` doesn't fire `onDisconnected`, so no auto-reconnect to the old server
- The `client.done` handler only calls `_handleUnexpectedDisconnect()` if that client is still `_client` (a replaced client's late `done` used to wipe the new connection)
- `AppState.connectionId` bumps on every successful connect (incl. auto-reconnect); `SSHService.serverKey` = `user@host:port[ via jump]`. Tabs compare them because a switch never shows a "disconnected" frame:
  - PTY: `_sessionConnId` mismatch → `_reconnect()` (fresh terminal + shell); the shell's `done` is ignored unless it's still `_session`
  - Tmux: `_listConnId` mismatch → clear + `_loadSessions()`
  - Agent: `_seenConnId` mismatch → clear sessions/RC/live and reload
  - Files: different `serverKey` → close the open file/image (Save would otherwise write it to the same path on the new server); same server (plain reconnect) keeps it
  - Chat: different `serverKey` → close the open session; plain reconnect keeps it

### SSH Service (`ssh_service.dart`)
- Keepalive: `keepAliveInterval: 20s` only sends pings; dartssh2 never notices a missing reply. `checkAlive()` (every 30s, and 6s after app resume) drops the connection when nothing at all arrives after a ping (`MonitoredSocket`), which starts the auto-reconnect. No SSH channels are opened for it
- dartssh2 leaves a channel that is still opening pending forever when the connection closes: open channels only through `_execute` / `_shell` / `_orLost`, which fail with "Connection lost". Otherwise callers with a busy flag (Chat `_polling`, PTY `_starting`) stay stuck after a reconnect
- **SFTP**: one shared `SftpClient` per connection (`_getSftp()`, reset on disconnect). `_client.sftp()` opens a new channel each call and dartssh2's `SftpClient.close()` doesn't close it, so per-call clients leaked channels until MaxSessions
- Home dir cached at connect via `executeCommandFast('echo $HOME')` — NOT `_client!.run()`. `run()` has a dartssh2 bug where it does not close the SSH channel after completion, leaving a slot permanently occupied. `executeCommandFast` properly awaits channel close via stream `onDone`.
- `resolvePath()` expands `~` to actual home dir (cached after connect)
- `startInteractiveShell({termType, width, height})` — PTY shell for PTY tab and Tmux
- `startRawSession(command)` — `bash -l -s` + PATH-fix subshell + stdin write + EOF (for Claude)
- `executeCommand(cmd)` — `bash -l -i -c` with stdout/stderr separation; filters bash startup warnings
- `executeCommandFast(cmd)` — `bash -c` (no login/interactive); faster, for tmux control and home dir detection
- `executeCommandPersistent(cmd)` — long-lived bash channel, marker-delimited, serialised. See "Persistent Shell" section. Used by tmux hot paths.
- `cancelCommand()` — closes `_activeCommand` session (no caller now)

### Connect Tab
- Profiles stored in SharedPreferences key `ssh_profiles` as JSON map
- Last-used connection and profiles stored in `getApplicationDocumentsDirectory()/ssh_config.json` AND mirrored to `/storage/emulated/0/Download/server_chat_servers.json` (Android) / `~/.config/server_chat/server_chat_servers.json` (Linux) so server profiles survive app uninstall/reinstall
- `AndroidManifest.xml` sets `android:hasFragileUserData="true"` and `android:allowBackup="true"` so Android prompts to keep app data when uninstalling
- AppBar: title is `Flexible` + ellipsis; Backup (`_exportServers`), Restore (`_importServers`, with `FilePicker` fallback for Android Scoped Storage after UID changes) and About (`_showAbout`: `showAboutDialog` with `package_info_plus` version + build number, licences page) live in one ⋮ `PopupMenuButton` so they don't overlap the title on narrow phones
- Saved-connection cards: tap = load into form (sets `_selectedProfile`), link icon = connect, swipe left (`_SwipeToReveal`, one open at a time via `_swipedProfile`) = red Delete button → confirm dialog. No bottom Delete button
- Bottom buttons: with a profile loaded, **Update "name"** (`_updateSelectedProfile`) overwrites it directly (e.g. after editing only tunnels) + **Save as…** (name dialog); otherwise just **Save**
- Tunnel rows: `List<_TunnelRow>` (each has `local`/`remote` TextEditingController); serialised by `_tunnelsString` getter

### PTY Tab (`pty_tab.dart`)
- Persistent full-screen xterm shell in the bottom nav; survives tab switches via `AutomaticKeepAliveClientMixin`
- `_startSession()` uses both `_isRunning` AND `_starting` (set synchronously before the first `await`) to prevent concurrent calls during the multi-rebuild connect cycle
- Auto-starts when `state.isConnected && !_isRunning && !_exited` in `build()` via `addPostFrameCallback`
- **Folder restore**: `_onTitle` (bash prompt title `user@host: dir`, `~` expanded; only the first-seen `user@host` is trusted so nested ssh / apps don't count) and `_onOsc` (OSC 7) keep `_shellCwd` + `_shellCwdServer`. A new shell on the same server (auto-reconnect after a drop, or ↻ after `exit`) starts with `cd "<last dir>" 2>/dev/null || cd "<currentPath>"`
- `runCommand(String cmd)` — public method (called via GlobalKey or directly) to send a command to the running session
- **Command suggestions**: `_trackInput(data)` intercepts `_terminal.onOutput` to maintain `_inputBuffer` (handles printable chars, backspace, Enter/Ctrl-C/Escape). After 300ms debounce, `_fetchSuggestions(prefix)` runs `grep -F '<prefix>' ~/.bash_history` via `executeCommandFast` (separate SSH channel, not the PTY). Results shown in `_SuggestionBar` — a 36px horizontal chip row between the terminal and `SpecialKeysBar`. Tapping a chip calls `_applySuggestion`: sends backspaces to clear the current input, then types the full command.
- **Copy/paste**: `_copySelection()` reads `_terminalController.selection` (xterm `BufferRange`), calls `_terminal.buffer.getText(selection)`, copies to system clipboard, clears selection. A `ListenableBuilder` on `_terminalController` shows a floating Copy/Deselect overlay whenever the user has long-pressed a word in the terminal. `_pasteFromClipboard()` reads `Clipboard.getData('text/plain')` and writes to `_session.stdin`. A `_PasteBar` (always-visible) sits above the suggestion bar.
- **Scrollback keyboard suppression**: passes `_scrollController` to `TerminalView` and wraps it in a `Listener` to detect vertical drag (`_isDragging`) and scrollback offset (`_isScrolledUp` when `maxScrollExtent - pixels > 8`). Sets `hardwareKeyboardOnly: _isScrolledUp || _isDragging` and calls `closeKeyboard()` / `TextInput.hide` so scrolling up or touching the terminal while viewing scrollback does not pop up the soft keyboard or jump the scroll position back to the bottom. Shows a floating `SCROLL  ✕` overlay button to jump back to the bottom.

### Files Tab (`file_edit_tab.dart`)
- SFTP-based open/save of remote files; path field auto-syncs with `AppState.currentPath` when no file is open
- **Open** (button / folder picker with "Select Folder"): `_openPath` stats the path — a folder opens in the tree (`_openDir`: sets `_treeRoot`, `_targetDir`, currentPath), a file opens in the editor
- **Folder tree** (`RemoteDirTree`, `lib/widgets/remote_dir_tree.dart`): lazy per-folder `SSHService.listDirEntries` (symlinks resolved, dirs first), go-up / hidden / refresh / hide header. Tap folder = expand + select as upload target (`_targetDir`); tap file = open it and auto-hide the tree. Toggle icon left of the path field brings it back (`_toggleTree`, roots at the open file's folder or currentPath if none). ≥700px wide: side-by-side; narrower: slides over the editor with a scrim. Kept mounted via `Offstage` so expansion survives hide/show; cleared on server switch
- **Upload**: target = `_targetDir` ?? `_treeRoot` ?? currentPath (shown in the sheet). "Upload Files" = `pickFiles(allowMultiple: true)` → one listing for name clashes → Overwrite / Skip existing / Cancel → `SSHService.uploadFiles` (one SFTP session, overall byte progress, per-file failures reported). Tree folder refreshed afterwards
- **Download path resolution**: checks `/storage/emulated/0/Download` first (Android public Downloads, visible to other apps); falls back to `getDownloadsDirectory()` then `getApplicationDocumentsDirectory()`. The platform-default path returns the app-private sandbox on Android which is invisible to file managers, so the public path is preferred.

## Build & Run

- Debug builds use applicationId `com.mobilecoder.server_chat.dev` (`applicationIdSuffix` in `build.gradle.kts`) so they install next to the Play version (different signing key). ColorOS needs the on-phone confirmation for `adb install` (else `Failure [-99]`)

- **Flutter 3.41.4 (Dart 3.11.1)** — pinned in CI. dartssh2 2.13.0 does not compile on Flutter ≥3.47 (Dart 3.13 type promotion), and a newer Flutter rewrites SDK-pinned entries in `pubspec.lock`
- macOS desktop: minimum 12.0 (newer Xcode rejects 10.15; set in `project.pbxproj` and forced on all pods in `macos/Podfile`) and the sandbox needs `network.client` for SSH. Running a newer Flutter here rewrites `macos/`, `ios/`, `pubspec.lock` and `analysis_options.yaml`: discard those changes
- `xterm` comes from upstream `TerminalStudio/xterm.dart` pinned at `d35ba2cc` (the `termius/xterm.dart` fork was deleted; its HEAD was that commit)
- Release signing: `android/key.properties` (git-ignored, `storeFile=../../keys/upload-keystore.jks`); a release build without the keystore fails instead of debug-signing

### Google Play publishing (`.github/workflows/publish.yml`)
- Push a `vX.Y.Z` tag → builds the signed AAB and uploads to the **internal** track (promote to production by hand in Play Console). Manual run (`gh workflow run publish.yml --ref <branch>`) takes the version from `pubspec.yaml`; add `-f publish=false` to build (AAB kept as a run artifact) without uploading — use it to test workflow changes, since a manual upload of an already-used version is rejected
- versionName = `X.Y.Z`, versionCode = `X*10000 + Y*100 + Z` (minor/patch ≤ 99); never reuse a version — Play rejects a used versionCode
- Secrets: `KEYSTORE_BASE64`, `STORE_PASSWORD`, `KEY_PASSWORD`, `KEY_ALIAS` (`upload`), `PLAY_SERVICE_ACCOUNT_JSON` (service account `play-publisher@server-chat-517305`, key in git-ignored `keys/`)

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

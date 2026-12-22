import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:flutter/material.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:dartssh2/dartssh2.dart';
import 'package:xterm/xterm.dart';
import '../models/app_state.dart';
import '../utils/theme.dart';
import '../widgets/connection_button.dart';
import '../widgets/special_keys_bar.dart';
import '../widgets/terminal_link_tap.dart';
import '../widgets/theme_switch_button.dart';
import 'connect_tab.dart';

const _lightTerminalTheme = TerminalTheme(
  cursor: Color(0xFF0d33f2),
  selection: Color(0x440d33f2),
  foreground: Color(0xFF101322),
  background: Color(0xFFf5f6f8),
  black: Color(0xFF101322),
  red: Color(0xFFCD3131),
  green: Color(0xFF0A8754),
  yellow: Color(0xFF866B00),
  blue: Color(0xFF0d33f2),
  magenta: Color(0xFFBC3FBC),
  cyan: Color(0xFF008B8B),
  white: Color(0xFF6E7681),
  brightBlack: Color(0xFF555F6E),
  brightRed: Color(0xFFCD3131),
  brightGreen: Color(0xFF0A8754),
  brightYellow: Color(0xFFB8860B),
  brightBlue: Color(0xFF2472C8),
  brightMagenta: Color(0xFFD670D6),
  brightCyan: Color(0xFF11A8CD),
  brightWhite: Color(0xFF101322),
  searchHitBackground: Color(0xFFFFFF2B),
  searchHitBackgroundCurrent: Color(0xFF31FF26),
  searchHitForeground: Color(0xFF000000),
);

// ---------------------------------------------------------------------------
// Data models for session tree

class _PaneData {
  final int index;
  final String id;
  final bool active;
  final int width;
  final int height;
  final int left;
  final int top;
  final String? currentCommand;
  _PaneData({
    required this.index,
    required this.id,
    required this.active,
    required this.width,
    required this.height,
    required this.left,
    required this.top,
    this.currentCommand,
  });
}

class _WindowData {
  final int index;
  final String name;
  final bool active;
  final bool zoomed;
  final List<_PaneData> panes;
  _WindowData({
    required this.index,
    required this.name,
    required this.active,
    required this.zoomed,
    required this.panes,
  });
}

class _SessionData {
  final String name;
  final bool attached;
  final List<_WindowData> windows;
  _SessionData({
    required this.name,
    required this.attached,
    required this.windows,
  });
}

// ---------------------------------------------------------------------------

class TmuxTab extends StatefulWidget {
  const TmuxTab({super.key});

  @override
  State<TmuxTab> createState() => _TmuxTabState();
}

class _TmuxTabState extends State<TmuxTab> with AutomaticKeepAliveClientMixin {
  List<_SessionData> _sessions = [];
  bool _loading = false;
  String? _error;
  /// AppState.connectionId the list was loaded for — a mismatch means we're
  /// now on another server, so the list is stale.
  int? _listConnId;
  // Session names whose tree tiles are expanded. Persisted across tab switches
  // (via AutomaticKeepAliveClientMixin) and across app restarts (SharedPreferences).
  final Set<String> _expandedSessions = {};

  static const _prefsKeyExpanded = 'tmux_expanded_sessions';

  @override
  bool get wantKeepAlive => true;

  @override
  void initState() {
    super.initState();
    _loadExpansionState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _loadSessions());
  }

  Future<void> _loadExpansionState() async {
    final prefs = await SharedPreferences.getInstance();
    final saved = prefs.getStringList(_prefsKeyExpanded) ?? const [];
    if (!mounted) return;
    setState(() {
      _expandedSessions
        ..clear()
        ..addAll(saved);
    });
  }

  Future<void> _saveExpansionState() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(_prefsKeyExpanded, _expandedSessions.toList());
  }

  void _toggleSessionExpanded(String name, bool expanded) {
    setState(() {
      if (expanded) {
        _expandedSessions.add(name);
      } else {
        _expandedSessions.remove(name);
      }
    });
    _saveExpansionState();
  }

  Future<void> _loadSessions() async {
    final state = context.read<AppState>();
    if (!state.isConnected) return;
    _listConnId = state.connectionId;

    setState(() {
      _loading = true;
      _error = null;
    });

    try {
      // One-shot query: all sessions + windows + panes
      final output = await state.sshService.executeCommand(
        'tmux list-panes -a -F '
        '"#{session_name}|||#{session_attached}|||#{window_index}|||#{window_name}|||#{window_active}|||#{pane_index}|||#{pane_id}|||#{pane_active}|||#{pane_width}|||#{pane_height}|||#{pane_left}|||#{pane_top}|||#{pane_current_command}|||#{window_zoomed_flag}"'
        ' 2>/dev/null || echo "NO_SESSIONS"',
      );

      final sessions = _parseSessionTree(output);
      setState(() {
        _sessions = sessions;
        _loading = false;
      });
    } catch (e) {
      setState(() {
        _error = e.toString();
        _loading = false;
      });
    }
  }

  List<_SessionData> _parseSessionTree(String output) {
    final lines = output
        .split('\n')
        .map((l) => l.trim())
        .where((l) => l.isNotEmpty && l != 'NO_SESSIONS')
        .toList();

    // session name → _SessionData (mutable during build)
    final Map<String, _SessionData> sessionMap = {};
    // session+window key → list of panes
    final Map<String, List<_PaneData>> panesMap = {};
    // session+window key → window metadata
    final Map<String, Map<String, dynamic>> windowMeta = {};

    for (final line in lines) {
      final parts = line.split('|||');
      if (parts.length < 12) continue;

      final sessionName = parts[0];
      final sessionAttached = parts[1] == '1';
      final windowIndex = int.tryParse(parts[2]) ?? 0;
      final windowName = parts[3];
      final windowActive = parts[4] == '1';
      final paneIndex = int.tryParse(parts[5]) ?? 0;
      final paneId = parts[6];
      final paneActive = parts[7] == '1';
      final paneWidth = int.tryParse(parts[8]) ?? 80;
      final paneHeight = int.tryParse(parts[9]) ?? 24;
      final paneLeft = int.tryParse(parts[10]) ?? 0;
      final paneTop = int.tryParse(parts[11]) ?? 0;
      final paneCurrentCommand = parts.length > 12 ? parts[12] : null;
      final windowZoomed = parts.length > 13 ? parts[13] == '1' : false;

      final winKey = '$sessionName|||$windowIndex';

      windowMeta[winKey] = {
        'index': windowIndex,
        'name': windowName,
        'active': windowActive,
        'zoomed': windowZoomed,
        'session': sessionName,
      };

      panesMap.putIfAbsent(winKey, () => []).add(_PaneData(
        index: paneIndex,
        id: paneId,
        active: paneActive,
        width: paneWidth,
        height: paneHeight,
        left: paneLeft,
        top: paneTop,
        currentCommand: paneCurrentCommand,
      ));

      if (!sessionMap.containsKey(sessionName)) {
        // Placeholder – windows added below
        sessionMap[sessionName] = _SessionData(
          name: sessionName,
          attached: sessionAttached,
          windows: [],
        );
      }
    }

    // Build final session list
    final result = <_SessionData>[];
    for (final entry in sessionMap.entries) {
      final sessionName = entry.key;
      final attached = entry.value.attached;

      final windows = <_WindowData>[];
      for (final winEntry in windowMeta.entries) {
        if (winEntry.value['session'] != sessionName) continue;
        final winKey = winEntry.key;
        final panes = panesMap[winKey] ?? [];
        panes.sort((a, b) => a.index.compareTo(b.index));
        windows.add(_WindowData(
          index: winEntry.value['index'] as int,
          name: winEntry.value['name'] as String,
          active: winEntry.value['active'] as bool,
          zoomed: winEntry.value['zoomed'] as bool,
          panes: panes,
        ));
      }
      windows.sort((a, b) => a.index.compareTo(b.index));
      result.add(_SessionData(name: sessionName, attached: attached, windows: windows));
    }
    result.sort((a, b) => a.name.compareTo(b.name));
    return result;
  }

  Future<void> _createSession(AppState state) async {
    try {
      await state.sshService.executeCommand(
        r'tmux new-session -d -s mobile$(date +%s)',
      );
      await _loadSessions();
    } catch (e) {
      setState(() => _error = e.toString());
    }
  }

  /// Open a tmux session, optionally jumping to a specific window. Pane-level
  /// entry was removed — tapping a pane in the overview now jumps to that
  /// pane's window and select-panes it within the attached session.
  void _openSession(AppState state, _SessionData session,
      {int? windowIndex, String? paneIdToFocus}) {
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => ChangeNotifierProvider.value(
          value: state,
          child: TmuxSessionPage(
            sessionName: session.name,
            state: state,
            initialWindowIndex: windowIndex,
            initialPaneIdToFocus: paneIdToFocus,
          ),
        ),
        fullscreenDialog: true,
      ),
    ).then((_) => _loadSessions()); // refresh on return
  }

  void _openConnectPage(BuildContext context, AppState state) {
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => ChangeNotifierProvider.value(
          value: state,
          child: const Scaffold(body: ConnectTab()),
        ),
        fullscreenDialog: true,
      ),
    ).then((_) { if (mounted) _loadSessions(); });
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final state = context.watch<AppState>();

    // Switched to another server: forget the old server's sessions.
    if (state.isConnected && _listConnId != null && _listConnId != state.connectionId) {
      _listConnId = state.connectionId;
      _sessions = [];
      _error = null;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _loadSessions();
      });
    } else if (state.isConnected && _sessions.isEmpty && !_loading && _error == null) {
      // Auto-load sessions whenever we become connected and have nothing loaded.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _loadSessions();
      });
    }

    if (!state.isConnected) {
      return Scaffold(
        appBar: AppBar(
          title: const Text('Tmux'),
          actions: [const ThemeSwitchButton(), const ConnectionButton()],
        ),
        body: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.link_off, size: 48, color: AppTheme.textSecondary),
              const SizedBox(height: 16),
              const Text(
                'Not connected',
                style: TextStyle(color: AppTheme.textSecondary, fontSize: 16),
              ),
              const SizedBox(height: 16),
              ElevatedButton.icon(
                onPressed: () => _openConnectPage(context, state),
                icon: const Icon(Icons.link),
                label: const Text('Connect'),
              ),
            ],
          ),
        ),
      );
    }

    return Scaffold(
      appBar: AppBar(
        title: const Text('Tmux'),
        actions: [
          IconButton(
            icon: const Icon(Icons.refresh),
            tooltip: 'Refresh',
            color: AppTheme.primaryBlue,
            onPressed: _loading ? null : _loadSessions,
          ),
          const ThemeSwitchButton(),
          const ConnectionButton(),
        ],
      ),
      body: Column(
        children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  'Sessions',
                  style: Theme.of(context).textTheme.titleMedium,
                ),
              ),
              ElevatedButton.icon(
                onPressed: _loading ? null : () => _createSession(state),
                icon: const Icon(Icons.add, size: 18),
                label: const Text('New Session'),
                style: ElevatedButton.styleFrom(
                  padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                ),
              ),
            ],
          ),
        ),
        if (_error != null)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
            child: Text(
              _error!,
              style: const TextStyle(color: Colors.red, fontSize: 13),
            ),
          ),
        Expanded(
          child: _loading
              ? const Center(child: CircularProgressIndicator())
              : _sessions.isEmpty
                  ? Center(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Text(
                            'No tmux sessions. Create one?',
                            style: TextStyle(
                              color: AppTheme.textSecondary,
                              fontSize: 15,
                            ),
                          ),
                          const SizedBox(height: 16),
                          ElevatedButton.icon(
                            onPressed: () => _createSession(state),
                            icon: const Icon(Icons.add),
                            label: const Text('New Session'),
                          ),
                        ],
                      ),
                    )
                  : ListView.builder(
                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
                      itemCount: _sessions.length,
                      itemBuilder: (context, index) {
                        final s = _sessions[index];
                        return _SessionTreeTile(
                          key: ValueKey('session-${s.name}'),
                          session: s,
                          initiallyExpanded: _expandedSessions.contains(s.name),
                          onExpandedChanged: (e) => _toggleSessionExpanded(s.name, e),
                          onSessionTap: () => _openSession(state, s),
                          onWindowTap: (winIndex) =>
                              _openSession(state, s, windowIndex: winIndex),
                          onPaneTap: (winIndex, paneId) =>
                              _openSession(state, s,
                                  windowIndex: winIndex, paneIdToFocus: paneId),
                        );
                      },
                    ),
        ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Session tree tile: Session → expandable Windows → expandable Panes

class _SessionTreeTile extends StatefulWidget {
  final _SessionData session;
  final bool initiallyExpanded;
  final ValueChanged<bool> onExpandedChanged;
  final VoidCallback onSessionTap;
  final void Function(int windowIndex) onWindowTap;
  final void Function(int windowIndex, String paneId) onPaneTap;

  const _SessionTreeTile({
    super.key,
    required this.session,
    required this.initiallyExpanded,
    required this.onExpandedChanged,
    required this.onSessionTap,
    required this.onWindowTap,
    required this.onPaneTap,
  });

  @override
  State<_SessionTreeTile> createState() => _SessionTreeTileState();
}

class _SessionTreeTileState extends State<_SessionTreeTile> {
  late bool _expanded;

  @override
  void initState() {
    super.initState();
    _expanded = widget.initiallyExpanded;
  }

  @override
  void didUpdateWidget(_SessionTreeTile oldWidget) {
    super.didUpdateWidget(oldWidget);
    // Pick up parent-driven changes (e.g. on first SharedPreferences load).
    if (oldWidget.initiallyExpanded != widget.initiallyExpanded &&
        _expanded != widget.initiallyExpanded) {
      _expanded = widget.initiallyExpanded;
    }
  }

  @override
  Widget build(BuildContext context) {
    final session = widget.session;

    return Card(
      margin: const EdgeInsets.symmetric(vertical: 4),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
      child: Column(
        children: [
          // Session row
          InkWell(
            onTap: widget.onSessionTap,
            borderRadius: BorderRadius.circular(10),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              child: Row(
                children: [
                  Icon(
                    Icons.terminal,
                    color: session.attached ? AppTheme.primaryBlue : AppTheme.textSecondary,
                    size: 22,
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Text(
                              session.name,
                              style: const TextStyle(
                                fontSize: 15,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            if (session.attached) ...[
                              const SizedBox(width: 6),
                              Container(
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 6, vertical: 2),
                                decoration: BoxDecoration(
                                  color: AppTheme.primaryBlue.withValues(alpha: 0.15),
                                  borderRadius: BorderRadius.circular(4),
                                ),
                                child: const Text(
                                  'attached',
                                  style: TextStyle(
                                    fontSize: 10,
                                    color: AppTheme.primaryBlue,
                                    fontWeight: FontWeight.w500,
                                  ),
                                ),
                              ),
                            ],
                          ],
                        ),
                        Text(
                          '${session.windows.length} window${session.windows.length != 1 ? 's' : ''}',
                          style: const TextStyle(
                            fontSize: 12,
                            color: AppTheme.textSecondary,
                          ),
                        ),
                      ],
                    ),
                  ),
                  // Expand/collapse for windows
                  IconButton(
                    icon: Icon(
                      _expanded ? Icons.expand_less : Icons.expand_more,
                      size: 20,
                      color: AppTheme.textSecondary,
                    ),
                    onPressed: () {
                      setState(() => _expanded = !_expanded);
                      widget.onExpandedChanged(_expanded);
                    },
                    visualDensity: VisualDensity.compact,
                    padding: EdgeInsets.zero,
                  ),
                  const Icon(Icons.chevron_right, size: 18, color: AppTheme.textSecondary),
                ],
              ),
            ),
          ),
          // Windows list (when expanded)
          if (_expanded)
            Column(
              children: session.windows.map((window) {
                return _WindowTile(
                  window: window,
                  onWindowTap: () => widget.onWindowTap(window.index),
                  onPaneTap: (paneId) => widget.onPaneTap(window.index, paneId),
                );
              }).toList(),
            ),
        ],
      ),
    );
  }
}

class _WindowTile extends StatefulWidget {
  final _WindowData window;
  final VoidCallback onWindowTap;
  final void Function(String paneId) onPaneTap;

  const _WindowTile({
    required this.window,
    required this.onWindowTap,
    required this.onPaneTap,
  });

  @override
  State<_WindowTile> createState() => _WindowTileState();
}

class _WindowTileState extends State<_WindowTile> {
  bool _expanded = false;

  @override
  void initState() {
    super.initState();
    _expanded = widget.window.active && widget.window.panes.length > 1;
  }

  @override
  Widget build(BuildContext context) {
    final window = widget.window;
    return Column(
      children: [
        InkWell(
          onTap: widget.onWindowTap,
          child: Padding(
            padding: const EdgeInsets.only(left: 36, right: 12, top: 8, bottom: 8),
            child: Row(
              children: [
                Icon(
                  Icons.tab,
                  size: 16,
                  color: window.active ? AppTheme.primaryBlue : AppTheme.textSecondary,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    '${window.index}: ${window.name}',
                    style: TextStyle(
                      fontSize: 13,
                      color: window.active ? AppTheme.primaryBlue : null,
                      fontWeight: window.active ? FontWeight.w600 : FontWeight.normal,
                    ),
                  ),
                ),
                Text(
                  '${window.panes.length} pane${window.panes.length != 1 ? 's' : ''}',
                  style: const TextStyle(fontSize: 11, color: AppTheme.textSecondary),
                ),
                if (window.panes.length > 1)
                  IconButton(
                    icon: Icon(
                      _expanded ? Icons.expand_less : Icons.expand_more,
                      size: 16,
                      color: AppTheme.textSecondary,
                    ),
                    onPressed: () => setState(() => _expanded = !_expanded),
                    visualDensity: VisualDensity.compact,
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(),
                  ),
              ],
            ),
          ),
        ),
        if (_expanded) ...[
          _PaneLayoutOverview(
            panes: window.panes,
            onPaneTap: widget.onPaneTap,
          ),
          ...window.panes.map((pane) => InkWell(
                onTap: () => widget.onPaneTap(pane.id),
                child: Padding(
                  padding: const EdgeInsets.only(left: 60, right: 12, top: 4, bottom: 4),
                  child: Row(
                    children: [
                      Icon(
                        Icons.crop_square,
                        size: 14,
                        color: pane.active ? Colors.green : AppTheme.textSecondary,
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          pane.currentCommand != null && pane.currentCommand!.isNotEmpty
                              ? 'Pane ${pane.index}  ${pane.currentCommand}  ${pane.width}×${pane.height}'
                              : 'Pane ${pane.index}  ${pane.width}×${pane.height}',
                          style: TextStyle(
                            fontSize: 12,
                            color: pane.active ? Colors.green : AppTheme.textSecondary,
                          ),
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ],
                  ),
                ),
              )),
        ],
      ],
    );
  }
}

// ---------------------------------------------------------------------------
// Pane layout overview: scaled diagram showing spatial positions of panes.

class _PaneLayoutOverview extends StatelessWidget {
  final List<_PaneData> panes;
  final void Function(String paneId) onPaneTap;

  const _PaneLayoutOverview({required this.panes, required this.onPaneTap});

  @override
  Widget build(BuildContext context) {
    if (panes.length <= 1) return const SizedBox.shrink();

    int maxRight = 0;
    int maxBottom = 0;
    for (final p in panes) {
      final r = p.left + p.width;
      final b = p.top + p.height;
      if (r > maxRight) maxRight = r;
      if (b > maxBottom) maxBottom = b;
    }
    if (maxRight == 0 || maxBottom == 0) return const SizedBox.shrink();

    final isDark = Theme.of(context).brightness == Brightness.dark;

    return Padding(
      padding: const EdgeInsets.only(left: 48, right: 12, top: 4, bottom: 6),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final availableW = constraints.maxWidth;
          final ratio = maxBottom / maxRight;
          // Ensure each pane is at least 22px tall so numbers are legible.
          final minPaneTermRows =
              panes.map((p) => p.height).reduce(math.min);
          final minRequired = minPaneTermRows > 0
              ? (maxBottom * 22.0 / minPaneTermRows)
              : 56.0;
          final diagramH = math
              .max((availableW * ratio).clamp(56.0, 120.0), minRequired)
              .clamp(0.0, 240.0);
          final scaleX = availableW / maxRight;
          final scaleY = diagramH / maxBottom;

          return SizedBox(
            height: diagramH,
            child: Stack(
              children: [
                // Background border
                Positioned.fill(
                  child: Container(
                    decoration: BoxDecoration(
                      border: Border.all(
                        color: isDark ? Colors.grey.shade600 : Colors.grey.shade400,
                      ),
                      borderRadius: BorderRadius.circular(4),
                    ),
                  ),
                ),
                // Each pane rectangle
                ...panes.map((pane) => Positioned(
                      left: pane.left * scaleX,
                      top: pane.top * scaleY,
                      width: pane.width * scaleX,
                      height: pane.height * scaleY,
                      child: GestureDetector(
                        onTap: () => onPaneTap(pane.id),
                        child: Container(
                          margin: const EdgeInsets.all(1.5),
                          decoration: BoxDecoration(
                            color: pane.active
                                ? Colors.green.withValues(alpha: 0.25)
                                : (isDark
                                    ? Colors.blueGrey.withValues(alpha: 0.2)
                                    : Colors.blueGrey.withValues(alpha: 0.12)),
                            border: Border.all(
                              color: pane.active ? Colors.green : Colors.blueGrey,
                              width: pane.active ? 1.5 : 1.0,
                            ),
                            borderRadius: BorderRadius.circular(2),
                          ),
                          alignment: Alignment.center,
                          child: Text(
                            '${pane.index}',
                            style: TextStyle(
                              fontSize: 11,
                              fontWeight: FontWeight.bold,
                              color: pane.active ? Colors.green : Colors.blueGrey,
                            ),
                          ),
                        ),
                      ),
                    )),
              ],
            ),
          );
        },
      ),
    );
  }
}

// ---------------------------------------------------------------------------

class TmuxSessionPage extends StatefulWidget {
  final String sessionName;
  final AppState state;
  final int? initialWindowIndex;
  /// Optional pane to focus inside the attached session right after attach.
  /// Unlike the old "pane mode", this only does one select-pane and then the
  /// page behaves as a window-mode page. The user can change focus afterwards
  /// via tmux's own input — we don't pin to this pane.
  final String? initialPaneIdToFocus;

  const TmuxSessionPage({
    super.key,
    required this.sessionName,
    required this.state,
    this.initialWindowIndex,
    this.initialPaneIdToFocus,
  });

  @override
  State<TmuxSessionPage> createState() => _TmuxSessionPageState();
}

class _TmuxSessionPageState extends State<TmuxSessionPage> {
  late final Terminal _terminal;
  late final TerminalController _terminalController;
  SSHSession? _session;
  bool _exited = false;
  double _fontSize = 13.0;
  // Pinch-to-zoom raw pointer tracking (bypasses gesture arena)
  final Map<int, Offset> _pointers = {};
  double _initialPinchDistance = 0;
  double _fontSizeAtPinchStart = 13.0;
  int _lastCols = 80;
  int _lastRows = 25;
  // Window/pane nav bar data
  List<_WindowData> _windows = [];
  int _activeWindowIndex = 0;
  String? _activePaneId;
  // Tmux prefix key (e.g. 'C-b' or 'C-s'), loaded from SharedPreferences.
  String _tmuxPrefix = 'C-b';
  // Tmux copy-mode scroll state
  bool _inCopyMode = false;
  double _dragAccum = 0; // accumulated vertical drag pixels
  bool _dragActive = false; // true once drag threshold crossed (survives rebuilds)
  String? _scrollTargetPaneId; // pane under the finger when drag started
  // Full-screen apps with mouse reporting (Claude Code) keep their own
  // scrollback; tmux history only holds what was printed before they started.
  // For those we send wheel events into the pane instead of copy-mode.
  String? _appScrollTarget; // pane last detected as such an app
  DateTime _appScrollAt = DateTime(0);
  int _appScrollW = 80, _appScrollH = 24;
  int _appWheelAccum = 0;
  final GlobalKey<TerminalViewState> _terminalViewKey = GlobalKey<TerminalViewState>();
  final GlobalKey _terminalKey = GlobalKey(); // for hit-testing pane at touch pos
  Timer? _longPressTimer; // long-press → enter copy mode
  // Manual pane zoom state — read from tmux on entry/refresh, toggled by AppBar btn.
  bool _isZoomed = false;

  @override
  void initState() {
    super.initState();
    _activeWindowIndex = widget.initialWindowIndex ?? 0;
    _activePaneId = widget.initialPaneIdToFocus;
    _terminal = Terminal(maxLines: 10000);
    _terminalController = TerminalController();
    _terminal.onOutput = (data) => _session?.stdin.add(Uint8List.fromList(utf8.encode(data)));
    _terminal.onResize = (w, h, pw, ph) {
      _lastCols = w;
      _lastRows = h;
      _session?.resizeTerminal(w, h);
    };
    _startSession();
    SharedPreferences.getInstance().then((prefs) {
      final saved = prefs.getString('tmux_prefix');
      if (saved != null && saved.isNotEmpty && mounted) {
        setState(() => _tmuxPrefix = saved);
      }
    });
  }

  Future<void> _saveTmuxPrefix(String prefix) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('tmux_prefix', prefix);
    if (mounted) setState(() => _tmuxPrefix = prefix);
  }

  Future<void> _loadWindowPaneData() async {
    try {
      final out = await widget.state.sshService.executeCommandPersistent(
        // -s = all panes of THIS session. (-a would list every session and
        // ignore -t, mixing in e.g. agent-rc's windows → wrong active window.)
        "tmux list-panes -s -t '=${widget.sessionName}' -F \""
        '#{window_index}|||#{window_name}|||#{window_active}|||#{pane_index}|||#{pane_id}|||#{pane_active}|||#{pane_width}|||#{pane_height}|||#{pane_left}|||#{pane_top}|||#{pane_current_command}|||#{window_zoomed_flag}'
        '" 2>/dev/null',
      );
      final Map<int, Map<String, dynamic>> winMeta = {};
      final Map<int, List<_PaneData>> winPanes = {};
      for (final line in out.split('\n').map((l) => l.trim()).where((l) => l.isNotEmpty)) {
        final p = line.split('|||');
        if (p.length < 11) continue;
        final wi = int.tryParse(p[0]) ?? 0;
        winMeta.putIfAbsent(wi, () => {'name': p[1], 'active': p[2] == '1', 'zoomed': p.length > 11 ? p[11] == '1' : false});
        winPanes.putIfAbsent(wi, () => []).add(_PaneData(
          index: int.tryParse(p[3]) ?? 0,
          id: p[4],
          active: p[5] == '1',
          width: int.tryParse(p[6]) ?? 80,
          height: int.tryParse(p[7]) ?? 24,
          left: int.tryParse(p[8]) ?? 0,
          top: int.tryParse(p[9]) ?? 0,
          currentCommand: p.length > 10 ? p[10] : null,
        ));
      }
      final windows = winMeta.entries.map((e) => _WindowData(
        index: e.key,
        name: e.value['name'] as String,
        active: e.value['active'] as bool,
        zoomed: e.value['zoomed'] as bool,
        panes: winPanes[e.key] ?? [],
      )).toList()..sort((a, b) => a.index.compareTo(b.index));

      if (!mounted) return;
      setState(() {
        _windows = windows;
        final activeWin = windows.firstWhere((w) => w.active, orElse: () => windows.isNotEmpty ? windows.first : _WindowData(index: 0, name: '', active: false, zoomed: false, panes: []));
        _activeWindowIndex = activeWin.index;
        final activePaneInWin = activeWin.panes.firstWhere((p) => p.active, orElse: () => activeWin.panes.isNotEmpty ? activeWin.panes.first : _PaneData(index: 0, id: '', active: false, width: 80, height: 24, left: 0, top: 0));
        // Always sync to tmux's currently-active pane (don't pin to first load),
        // otherwise the zoom button targets whatever pane was active when the
        // page first opened — not the user's current focus.
        if (activePaneInWin.id.isNotEmpty) _activePaneId = activePaneInWin.id;
        _isZoomed = activeWin.zoomed;
      });
    } catch (_) {}
  }

  // ---- Tmux copy-mode scroll -----------------------------------------------

  String get _currentTarget {
    if (_scrollTargetPaneId != null) return _scrollTargetPaneId!;
    if (_activePaneId != null) return _activePaneId!;
    // Try to derive active pane id from loaded window data before falling back.
    final win = _windows.isEmpty ? null
        : _windows.firstWhere((w) => w.index == _activeWindowIndex,
            orElse: () => _windows.first);
    final pane = win?.panes.firstWhere((p) => p.active,
        orElse: () => win.panes.isNotEmpty ? win.panes.first : _PaneData(index: 0, id: '', active: false, width: 80, height: 24, left: 0, top: 0));
    if (pane != null && pane.id.isNotEmpty) return pane.id;
    return '${widget.sessionName}:$_activeWindowIndex';
  }

  /// Find which pane (from [_windows]) the pixel position [pos] falls in,
  /// given the terminal widget's pixel [size]. Returns pane id or null.
  String? _paneIdAtPixel(Offset pos, Size size) {
    final win = _windows.isEmpty ? null
        : _windows.firstWhere((w) => w.index == _activeWindowIndex,
            orElse: () => _windows.first);
    if (win == null || win.panes.isEmpty) return null;
    if (win.panes.length == 1) return win.panes.first.id;
    // Derive total terminal grid from the union of pane extents, not _lastCols/Rows,
    // so cell size is accurate even before the first resize event fires.
    int totalCols = 0, totalRows = 0;
    for (final p in win.panes) {
      final r = p.left + p.width;
      final b = p.top + p.height;
      if (r > totalCols) totalCols = r;
      if (b > totalRows) totalRows = b;
    }
    // Fall back to _lastCols/_lastRows if pane data is missing.
    if (totalCols <= 0) totalCols = _lastCols;
    if (totalRows <= 0) totalRows = _lastRows;
    if (totalCols <= 0 || totalRows <= 0) return null;
    final cellW = size.width / totalCols;
    final cellH = size.height / totalRows;
    final col = pos.dx / cellW;
    final row = pos.dy / cellH;
    // Find closest pane — use centre-distance to handle separator columns
    // gracefully rather than strict boundary membership.
    _PaneData? best;
    double bestDist = double.infinity;
    for (final pane in win.panes) {
      final cx = pane.left + pane.width / 2.0;
      final cy = pane.top  + pane.height / 2.0;
      final dx = col - cx;
      final dy = row - cy;
      // Weight horizontal distance more to handle left/right splits better.
      final dist = dx * dx * 1.5 + dy * dy;
      if (dist < bestDist) {
        bestDist = dist;
        best = pane;
      }
    }
    return best?.id;
  }

  /// Scroll up/down N lines in tmux copy-mode via SSH exec.
  /// lines > 0 = scroll-up (finger dragged down), lines < 0 = scroll-down.
  /// When scrolling down and the offset reaches 0 (bottom), exits copy-mode automatically.
  void _tmuxScroll(int lines) {
    if (!widget.state.sshService.isConnected) return;
    final target = _currentTarget;
    final dir = lines > 0 ? 'scroll-up' : 'scroll-down';
    final count = lines.abs();
    final scrollKeys = List.filled(count, "tmux send-keys -X -t '$target' $dir").join('; ');

    // Recently confirmed app pane (same gesture / wheel burst): just send
    // wheel events, one per 3 lines like a real mouse notch.
    if (!_inCopyMode &&
        _appScrollTarget == target &&
        DateTime.now().difference(_appScrollAt) < const Duration(milliseconds: 1500)) {
      _appScrollAt = DateTime.now();
      _appWheelAccum += lines;
      final events = _appWheelAccum ~/ 3;
      if (events == 0) return;
      _appWheelAccum -= events * 3;
      final btn = events > 0 ? 64 : 65; // SGR wheel up / down
      final x = (_appScrollW / 2).ceil(), y = (_appScrollH / 2).ceil();
      final send = List.filled(events.abs(),
          "tmux send-keys -t '$target' -l \"\$(printf '\\033[<$btn;$x;${y}M')\"").join('; ');
      widget.state.sshService.executeCommandPersistent(send)
          .catchError((e) { debugPrint('[tmux-scroll] error: $e'); return ''; });
      return;
    }

    if (!_inCopyMode) {
      // Unknown pane: one round trip decides. Alt-screen + SGR mouse and not
      // already in copy-mode → wheel event into the app; else copy-mode scroll.
      final btn = lines > 0 ? 64 : 65;
      widget.state.sshService.executeCommandPersistent(
        "set -- \$(tmux display-message -p -t '$target' "
        "'#{pane_in_mode} #{alternate_on} #{mouse_sgr_flag} #{pane_width} #{pane_height}'); "
        "if [ \"\$1\" = 0 ] && [ \"\$2\" = 1 ] && [ \"\$3\" = 1 ]; then "
        "tmux send-keys -t '$target' -l \"\$(printf '\\033[<$btn;%d;%dM' \$(( (\$4+1)/2 )) \$(( (\$5+1)/2 )))\"; "
        "echo \"APP \$4 \$5\"; "
        "else tmux copy-mode -t '$target'; $scrollKeys; "
        "echo \"COPY \$(tmux display-message -p -t '$target' '#{scroll_position}')\"; fi",
      ).then((out) {
        if (!mounted) return;
        final f = out.trim().split(RegExp(r'\s+'));
        if (f.isNotEmpty && f[0] == 'APP') {
          _appScrollTarget = target;
          _appScrollAt = DateTime.now();
          _appWheelAccum = 0;
          _appScrollW = int.tryParse(f.length > 1 ? f[1] : '') ?? 80;
          _appScrollH = int.tryParse(f.length > 2 ? f[2] : '') ?? 24;
        } else if (f.isNotEmpty && f[0] == 'COPY') {
          _appScrollTarget = null;
          final offset = int.tryParse(f.length > 1 ? f[1] : '') ?? -1;
          if (lines < 0 && offset == 0) {
            // Scrolled down to the bottom on the first step — nothing to show.
            widget.state.sshService.executeCommandPersistent(
                "tmux send-keys -X -t '$target' cancel").catchError((_) => '');
          } else {
            setState(() => _inCopyMode = true);
          }
        }
      }).catchError((e) { debugPrint('[tmux-scroll] error: $e'); });
      return;
    }

    if (lines < 0) {
      // Scroll-down: after scrolling, check if we've hit the bottom (offset=0).
      // If so, exit copy-mode automatically.
      widget.state.sshService.executeCommandPersistent(
        "tmux copy-mode -t '$target'; $scrollKeys; "
        "tmux display-message -p -t '$target' '#{scroll_position}'",
      ).then((out) {
        final offset = int.tryParse(out.trim()) ?? -1;
        if (offset == 0 && mounted) _exitCopyMode();
      }).catchError((e) { debugPrint('[tmux-scroll] error: $e'); });
    } else {
      widget.state.sshService.executeCommandPersistent(
        "tmux copy-mode -t '$target'; $scrollKeys",
      ).catchError((e) { debugPrint('[tmux-scroll] error: $e'); return ''; });
    }
  }

  void _exitCopyMode() {
    if (!_inCopyMode) return;
    setState(() => _inCopyMode = false);
    // Send cancel via the attached PTY stdin — tmux receives it directly.
    _session?.stdin.add(utf8.encode('q'));
  }

  /// Capture the visible pane + scrollback as text, show it in a bottom sheet
  /// with native Android text selection. The user selects with handles and
  /// uses the system COPY menu — far more reliable than tmux copy-mode on mobile.
  /// Auto-scrolls to bottom on open and refreshes every 1.5s while open.
  Future<void> _showCaptureSheet() async {
    if (!widget.state.sshService.isConnected) return;

    Future<String> capture() async {
      try {
        // Refresh window/pane data first so _activeWindowIndex tracks any
        // window switch the user made inside tmux while the sheet is open.
        await _loadWindowPaneData();
        // Resolve the pane explicitly. A window target is NOT reliable here:
        // tmux resolves it against its own notion of the window's current pane,
        // which can lag the focus our attached client sees, so we'd capture a
        // neighbouring pane (typically the first/top one) instead.
        final target = await _resolveActivePaneId();
        if (target == null || target.isEmpty) return '';
        // -p print to stdout, -S -2000 start 2000 lines back, -J join wrapped lines
        final raw = await widget.state.sshService.executeCommandPersistent(
          "tmux capture-pane -p -J -S -2000 -t '$target' 2>/dev/null",
        );
        // Strip leading/trailing blank lines but preserve internal blanks.
        final lines = raw.split('\n');
        int first = 0;
        while (first < lines.length && lines[first].trim().isEmpty) {
          first++;
        }
        int last = lines.length - 1;
        while (last >= first && lines[last].trim().isEmpty) {
          last--;
        }
        return (first > last) ? '' : lines.sublist(first, last + 1).join('\n');
      } catch (_) {
        return '';
      }
    }

    final initial = await capture();
    if (!mounted) return;
    final isDark = Theme.of(context).brightness == Brightness.dark;

    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: isDark ? AppTheme.surfaceDark : AppTheme.surfaceLight,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (ctx) {
        // Auto-refresh state encapsulated inside the sheet.
        return _CaptureSheet(
          initial: initial,
          onRefresh: capture,
          isDark: isDark,
        );
      },
    );
  }

  /// Resolve the currently-focused pane id by querying tmux directly.
  /// Always prefers tmux's live "active pane" of the current window — the
  /// user can change focus inside tmux at any time and we want zoom/copy
  /// operations to follow whatever they're looking at.
  Future<String?> _resolveActivePaneId() async {
    if (!widget.state.sshService.isConnected) return _activePaneId;
    // Use the live window index (kept current by _loadWindowPaneData), NOT the
    // frozen one we were constructed with — the user can switch windows inside
    // tmux and copy/zoom must follow them.
    final winTarget = '${widget.sessionName}:$_activeWindowIndex';
    try {
      final out = await widget.state.sshService.executeCommandPersistent(
        "tmux display-message -p -t '$winTarget' '#{pane_id}' 2>/dev/null",
      );
      final id = out.trim();
      if (id.isNotEmpty) return id;
    } catch (_) {}
    return _activePaneId;
  }

  /// Read the active pane's zoom flag from tmux and update _isZoomed.
  Future<void> _refreshZoomState() async {
    final target = await _resolveActivePaneId();
    if (target == null || target.isEmpty) return;
    try {
      final result = await widget.state.sshService.executeCommandPersistent(
        'tmux display-message -p "#{window_zoomed_flag}" -t $target 2>/dev/null',
      );
      final zoomed = result.trim() == '1';
      if (mounted && zoomed != _isZoomed) {
        setState(() => _isZoomed = zoomed);
      }
    } catch (_) {}
  }

  /// Toggle pane zoom on whichever pane currently has focus in tmux.
  Future<void> _toggleZoom() async {
    final target = await _resolveActivePaneId();
    if (target == null || target.isEmpty) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('No active pane'), duration: Duration(seconds: 1)),
        );
      }
      return;
    }
    try {
      await widget.state.sshService.executeCommandPersistent(
        'tmux resize-pane -Z -t $target 2>/dev/null',
      );
      if (mounted) setState(() => _isZoomed = !_isZoomed);
      await Future.delayed(const Duration(milliseconds: 150));
      await _refreshZoomState();
    } catch (_) {}
  }

  Future<void> _startSession() async {
    try {
      final session = await widget.state.sshService.startInteractiveShell(
        width: _lastCols,
        height: _lastRows,
      );
      _session = session;
      session.resizeTerminal(_lastCols, _lastRows);

      session.stdout.listen((data) {
        _terminal.write(utf8.decode(data, allowMalformed: true));
      });
      session.stderr.listen((data) {
        _terminal.write(utf8.decode(data, allowMalformed: true));
      });
      session.done.then((_) {
        if (mounted) setState(() => _exited = true);
      });

      // Build attach command. Always include select-window when we know the
      // target window — pane IDs are session-global but tmux's per-client
      // active-window pointer doesn't follow a select-pane from a separate
      // exec channel. So the attached client must land on the right window
      // up front; the later executeCommandFast does the pane focus + zoom.
      final attachCmd = StringBuffer(
        'tmux set -g mouse on 2>/dev/null; tmux attach -t ${widget.sessionName}',
      );
      if (widget.initialWindowIndex != null) {
        attachCmd.write(' \\; select-window -t ${widget.sessionName}:${widget.initialWindowIndex}');
      }
      attachCmd.write('\n');
      session.stdin.add(utf8.encode(attachCmd.toString()));

      // After attach settles, optionally focus a pane (when the user tapped
      // a specific pane in the overview). After this one-shot select-pane,
      // tmux's own focus is authoritative — we don't pin to it.
      Future.delayed(const Duration(milliseconds: 600), () async {
        if (!mounted) return;
        try {
          if (widget.initialPaneIdToFocus != null) {
            await widget.state.sshService.executeCommandPersistent(
              'tmux select-pane -t ${widget.initialPaneIdToFocus!} 2>/dev/null; true',
            );
          }
          // Read current zoom state for the AppBar toggle indicator.
          await _refreshZoomState();
        } catch (_) {}
        if (mounted) _loadWindowPaneData();
      });
    } catch (e) {
      if (mounted) {
        _terminal.write('\r\nError: $e\r\n');
        setState(() => _exited = true);
      }
    }
  }

  /// Wraps _sendKey: routes keys appropriately based on mode.
  void _sendKeyWithCopyMode(String key) {
    if (_inCopyMode) {
      // In copy-mode: Up/Down scroll further; anything else exits first.
      if (key == 'Up') { _tmuxScroll(3); return; }
      if (key == 'Down') { _tmuxScroll(-3); return; }
      _exitCopyMode();
      if (key == 'Escape') return;
    }
    _sendKey(key);
  }

  void _sendRaw(List<int> bytes) {
    _session?.stdin.add(Uint8List.fromList(bytes));
  }

  void _sendKey(String key) {
    final dashIdx = key.indexOf('-');
    if (dashIdx > 0) {
      // Key has modifier prefix, e.g. "C-v", "CS-Up", "CSA-b"
      final mods = key.substring(0, dashIdx);
      final base = key.substring(dashIdx + 1);
      _sendModified(base,
          ctrl: mods.contains('C'),
          shift: mods.contains('S'),
          alt: mods.contains('A'));
      return;
    }
    switch (key) {
      case 'Escape': _sendRaw([0x1b]);
      case 'Tab':    _sendRaw([0x09]);
      case 'Enter':  _sendRaw([0x0d]);
      case 'Home':   _sendRaw([0x1b, 0x5b, 0x48]);
      case 'End':    _sendRaw([0x1b, 0x5b, 0x46]);
      case 'Delete': _sendRaw([0x1b, 0x5b, 0x33, 0x7e]);
      case 'Up':     _sendRaw([0x1b, 0x5b, 0x41]);
      case 'Down':   _sendRaw([0x1b, 0x5b, 0x42]);
      case 'Right':  _sendRaw([0x1b, 0x5b, 0x43]);
      case 'Left':   _sendRaw([0x1b, 0x5b, 0x44]);
      default:
        // Single printable character (e.g. '`', '|')
        if (key.length == 1) _session?.stdin.add(Uint8List.fromList(utf8.encode(key)));
    }
  }

  // xterm modifier encoding: code = 1 + Shift(1) + Alt(2) + Ctrl(4)
  void _sendModified(String base, {bool ctrl = false, bool shift = false, bool alt = false}) {
    final code = 1 + (shift ? 1 : 0) + (alt ? 2 : 0) + (ctrl ? 4 : 0);
    switch (base) {
      case 'Up':    _sendRaw([0x1b, 0x5b, 0x31, 0x3b, 0x30 + code, 0x41]); return;
      case 'Down':  _sendRaw([0x1b, 0x5b, 0x31, 0x3b, 0x30 + code, 0x42]); return;
      case 'Right': _sendRaw([0x1b, 0x5b, 0x31, 0x3b, 0x30 + code, 0x43]); return;
      case 'Left':  _sendRaw([0x1b, 0x5b, 0x31, 0x3b, 0x30 + code, 0x44]); return;
    }
    if (base.length != 1) return;
    final ch = base.toLowerCase().codeUnitAt(0);
    final bytes = <int>[];
    if (alt) bytes.add(0x1b);                          // Alt → ESC prefix
    if (ctrl && ch >= 97 && ch <= 122) {
      bytes.add(ch - 96);                              // Ctrl+letter → 0x01–0x1a
    } else if (shift) {
      bytes.add(base.toUpperCase().codeUnitAt(0));     // Shift+letter → uppercase
    } else {
      bytes.add(ch);
    }
    if (bytes.isNotEmpty) _sendRaw(bytes);
  }

  @override
  void dispose() {
    // No tmux work in dispose. Zoom state is managed manually via the AppBar
    // toggle button and persists across page transitions (since it's tmux
    // server-side state). This avoids dispose-vs-startSession SSH races.
    _longPressTimer?.cancel();
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    _session?.close();
    _terminalController.dispose();
    super.dispose();
  }


  // ---- Build --------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final isLandscape = MediaQuery.of(context).orientation == Orientation.landscape;
    if (isLandscape) {
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    } else {
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    }

    // Pixels of drag per tmux scroll line. Smaller = faster scrolling.
    const double pixelsPerLine = 18.0;
    // Minimum drag before scroll starts, to avoid accidental scrolls on taps.
    const double dragThreshold = 6.0;
    // Single Listener handles pinch-to-zoom, mouse-wheel scroll, AND
    // single-finger drag scroll. Using Listener (not GestureDetector) means
    // we never enter the gesture arena, so TerminalView cannot steal touches.
    // In pane-zoom mode: drag/wheel → xterm native scroll (instant, no SSH).
    // In session/multi-pane mode: drag/wheel → tmux copy-mode (SSH round-trip).
    final terminalWidget = Listener(
      onPointerSignal: (e) {
        if (e is PointerScrollEvent) {
          // scrollDelta.dy > 0 = wheel down = scroll toward older content (up)
          final lines = (e.scrollDelta.dy / pixelsPerLine).round();
          if (lines != 0) _tmuxScroll(lines);
        }
      },
      onPointerDown: (e) {
        _pointers[e.pointer] = e.localPosition;
        _dragActive = false;
        if (_pointers.length == 1) {
          // Identify the pane under the touch so single-finger drag scrolls
          // that specific pane (not the whole-window active one).
          final rb = _terminalKey.currentContext?.findRenderObject() as RenderBox?;
          if (rb != null) {
            _scrollTargetPaneId = _paneIdAtPixel(e.localPosition, rb.size);
          }
          _dragAccum = 0;
          // Long-press opens the "capture pane & select text" sheet — uses
          // tmux capture-pane to grab the visible region + scrollback, then
          // shows a SelectableText for native Android selection.
          _longPressTimer?.cancel();
          _longPressTimer = Timer(const Duration(milliseconds: 600), () {
            if (_pointers.length == 1 && !_dragActive && mounted) {
              _showCaptureSheet();
            }
          });
        } else if (_pointers.length == 2) {
          _dragAccum = 0;
          _dragActive = false;
          // Two-finger always = pinch-to-zoom (in all modes)
          final pts = _pointers.values.toList();
          _initialPinchDistance = (pts[0] - pts[1]).distance;
          _fontSizeAtPinchStart = _fontSize;
        }
      },
      onPointerMove: (e) {
        final prev = _pointers[e.pointer];
        _pointers[e.pointer] = e.localPosition;
        if (_pointers.length == 2 && _initialPinchDistance > 0) {
          final pts = _pointers.values.toList();
          final dist = (pts[0] - pts[1]).distance;
          setState(() {
            _fontSize = (_fontSizeAtPinchStart * dist / _initialPinchDistance).clamp(7.0, 28.0);
          });
        } else if (_pointers.length == 1 && prev != null) {
          final dy = e.localPosition.dy - prev.dy;
          _dragAccum += dy;
          if (!_dragActive && _dragAccum.abs() < dragThreshold) return;
          _longPressTimer?.cancel();
          _longPressTimer = null;
          _dragActive = true;
          final lines = (_dragAccum / pixelsPerLine).truncate();
          if (lines != 0) {
            _dragAccum -= lines * pixelsPerLine;
            _tmuxScroll(lines);
          }
        }
      },
      onPointerUp: (e) {
        _longPressTimer?.cancel();
        _longPressTimer = null;
        _pointers.remove(e.pointer);
        if (_pointers.isEmpty) {
          _dragAccum = 0;
          _dragActive = false;
          _scrollTargetPaneId = null;
        }
      },
      onPointerCancel: (e) {
        _longPressTimer?.cancel();
        _longPressTimer = null;
        _pointers.remove(e.pointer);
        if (_pointers.isEmpty) {
          _dragAccum = 0;
          _dragActive = false;
          _scrollTargetPaneId = null;
        }
      },
        child: Container(
          key: _terminalKey,
          color: isDark ? Colors.black : const Color(0xFFf5f6f8),
          child: TerminalLinkTap(
            terminal: _terminal,
            controller: _terminalController,
            viewKey: _terminalViewKey,
            child: TerminalView(
              _terminal,
              key: _terminalViewKey,
              controller: _terminalController,
              theme: isDark ? TerminalThemes.defaultTheme : _lightTerminalTheme,
              padding: EdgeInsets.zero,
              textStyle: TerminalStyle(fontSize: _fontSize),
              // In copy mode: suppress soft keyboard but keep terminal input handling
              // so the Listener-based drag scroll continues to work.
              hardwareKeyboardOnly: _inCopyMode,
            ),
          ),
        ),
    );

    return Scaffold(
      appBar: isLandscape
          ? null
          : AppBar(
              title: Text(widget.sessionName, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
              actions: [
                IconButton(
                  icon: Icon(
                    _isZoomed ? Icons.fullscreen_exit : Icons.fullscreen,
                    size: 22,
                    color: _isZoomed ? AppTheme.primaryBlue : null,
                  ),
                  onPressed: _toggleZoom,
                  tooltip: _isZoomed ? 'Unzoom pane' : 'Zoom active pane',
                ),
                IconButton(
                  icon: const Icon(Icons.content_copy, size: 20),
                  onPressed: _showCaptureSheet,
                  tooltip: 'Copy text from pane',
                ),
                const ConnectionButton(),
              ],
            ),
      body: Column(
        children: [
          Expanded(
            child: Stack(
              children: [
                terminalWidget,
                // Scroll-mode badge — tap to exit scrollback (return to live view)
                if (_inCopyMode)
                  Positioned(
                    top: 8,
                    right: 8,
                    child: GestureDetector(
                      onTap: _exitCopyMode,
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                        decoration: BoxDecoration(
                          color: Colors.orange.withValues(alpha: 0.85),
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: const Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(Icons.unfold_more, size: 12, color: Colors.white),
                            SizedBox(width: 4),
                            Text('SCROLL  ✕', style: TextStyle(fontSize: 11, color: Colors.white, fontWeight: FontWeight.w700)),
                          ],
                        ),
                      ),
                    ),
                  ),
                if (_exited)
                  Container(
                    color: Colors.black54,
                    alignment: Alignment.center,
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const Text(
                          'Session ended',
                          style: TextStyle(color: Colors.white, fontSize: 18, fontWeight: FontWeight.w600),
                        ),
                        const SizedBox(height: 16),
                        ElevatedButton(
                          onPressed: () => Navigator.of(context).pop(),
                          child: const Text('Close'),
                        ),
                      ],
                    ),
                  ),
              ],
            ),
          ),
          SpecialKeysBar(
            onKey: _sendKeyWithCopyMode,
            prefix: _tmuxPrefix,
            onPrefixChanged: _saveTmuxPrefix,
          ),
        ],
      ),
    );
  }
}

/// Bottom sheet showing live-updating tmux pane content with native text selection.
/// Auto-scrolls to bottom on open and refreshes every 1.5s. Stops auto-scroll
/// once the user has scrolled away from the bottom (to not fight their reading).
class _CaptureSheet extends StatefulWidget {
  final String initial;
  final Future<String> Function() onRefresh;
  final bool isDark;
  const _CaptureSheet({
    required this.initial,
    required this.onRefresh,
    required this.isDark,
  });
  @override
  State<_CaptureSheet> createState() => _CaptureSheetState();
}

class _CaptureSheetState extends State<_CaptureSheet> {
  late String _text;
  Timer? _refreshTimer;
  final ScrollController _innerScrollCtl = ScrollController();
  bool _autoScroll = true;
  bool _liveUpdate = true;

  @override
  void initState() {
    super.initState();
    _text = widget.initial;
    _innerScrollCtl.addListener(_onScroll);
    WidgetsBinding.instance.addPostFrameCallback((_) => _scrollToBottom());
    _startTimer();
  }

  void _startTimer() {
    _refreshTimer?.cancel();
    _refreshTimer = Timer.periodic(const Duration(milliseconds: 1500), (_) async {
      if (!mounted || !_liveUpdate) return;
      final fresh = await widget.onRefresh();
      if (!mounted) return;
      if (fresh != _text) {
        setState(() => _text = fresh);
        if (_autoScroll) {
          WidgetsBinding.instance.addPostFrameCallback((_) => _scrollToBottom());
        }
      }
    });
  }

  void _onScroll() {
    if (!_innerScrollCtl.hasClients) return;
    final pos = _innerScrollCtl.position;
    // Within 50px of bottom = "at bottom"; further away = user scrolled up.
    final atBottom = (pos.maxScrollExtent - pos.pixels) < 50;
    if (atBottom != _autoScroll) {
      setState(() => _autoScroll = atBottom);
    }
  }

  void _scrollToBottom() {
    if (!_innerScrollCtl.hasClients) return;
    _innerScrollCtl.jumpTo(_innerScrollCtl.position.maxScrollExtent);
  }

  @override
  void dispose() {
    _refreshTimer?.cancel();
    _innerScrollCtl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return DraggableScrollableSheet(
      initialChildSize: 0.7,
      minChildSize: 0.3,
      maxChildSize: 0.95,
      expand: false,
      builder: (ctx, sheetScrollCtl) => Column(
        children: [
          Container(
            margin: const EdgeInsets.symmetric(vertical: 8),
            width: 36, height: 4,
            decoration: BoxDecoration(
              color: Colors.grey.withValues(alpha: 0.4),
              borderRadius: BorderRadius.circular(2),
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
            child: Row(
              children: [
                const Text(
                  'Select text to copy',
                  style: TextStyle(fontWeight: FontWeight.w600),
                ),
                const SizedBox(width: 8),
                if (_liveUpdate)
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                    decoration: BoxDecoration(
                      color: Colors.green.withValues(alpha: 0.15),
                      borderRadius: BorderRadius.circular(4),
                    ),
                    child: const Text('LIVE',
                        style: TextStyle(fontSize: 9, color: Colors.green, fontWeight: FontWeight.w700)),
                  ),
                const Spacer(),
                IconButton(
                  icon: Icon(_liveUpdate ? Icons.pause : Icons.play_arrow, size: 18),
                  tooltip: _liveUpdate ? 'Pause auto-refresh' : 'Resume auto-refresh',
                  onPressed: () => setState(() => _liveUpdate = !_liveUpdate),
                ),
                IconButton(
                  icon: const Icon(Icons.vertical_align_bottom, size: 18),
                  tooltip: 'Jump to bottom',
                  onPressed: () {
                    _scrollToBottom();
                    setState(() => _autoScroll = true);
                  },
                ),
                IconButton(
                  icon: const Icon(Icons.copy_all, size: 18),
                  tooltip: 'Copy all',
                  onPressed: _text.isEmpty ? null : () {
                    Clipboard.setData(ClipboardData(text: _text));
                    Navigator.pop(context);
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(content: Text('Copied all'), duration: Duration(seconds: 1)),
                    );
                  },
                ),
                IconButton(
                  icon: const Icon(Icons.close),
                  onPressed: () => Navigator.pop(context),
                ),
              ],
            ),
          ),
          const Divider(height: 1),
          Expanded(
            child: _text.isEmpty
                ? const Center(child: Text('Pane is empty', style: TextStyle(color: Colors.grey)))
                : SingleChildScrollView(
                    controller: _innerScrollCtl,
                    padding: const EdgeInsets.all(12),
                    child: SelectableText(
                      _text,
                      style: TextStyle(
                        fontFamily: 'monospace',
                        fontSize: 12,
                        color: widget.isDark ? AppTheme.textPrimaryDark : AppTheme.textPrimaryLight,
                      ),
                    ),
                  ),
          ),
        ],
      ),
    );
  }
}

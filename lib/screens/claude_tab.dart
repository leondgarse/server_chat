import 'dart:async';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../models/app_state.dart';
import '../services/codex_script.dart';
import '../utils/text_truncator.dart';
import '../utils/theme.dart';
import '../widgets/remote_path_picker.dart';
import '../widgets/connection_button.dart';
import '../widgets/theme_switch_button.dart';
import 'tmux_tab.dart';

/// Window prefixes for agents launched in tmux.
const String _rcPrefix = 'crc-';
const String _agyRcPrefix = 'arc-';
const String _codexPrefix = 'codex-';

String _prefix(String provider) => switch (provider) {
  'codex' => _codexPrefix,
  'agy' => _agyRcPrefix,
  _ => _rcPrefix,
};

/// Shared tmux session that hosts every Remote Control process, one window
/// each (window name = `crc-<id8>` / `arc-<id8>`).
const String _rcSession = 'agent-rc';

/// Sessions shown per section until "Show all" is tapped.
const int _collapsedCount = 5;
/// Fetch a few extra so empty/aborted sessions filtered out client-side
/// don't leave the collapsed list short.
const int _collapsedFetch = 8;
const int _expandedFetch = 100;

bool _isRcSessionName(String name) =>
    name.startsWith(_rcPrefix) || name.startsWith(_agyRcPrefix) || name.startsWith(_codexPrefix);

/// One agent conversation for a working directory.
class ClaudeHistorySession {
  final String id;
  final DateTime modified;
  final int sizeBytes;
  final int userTurns;
  final String title;
  final String? lastPrompt;
  final String provider;

  ClaudeHistorySession({
    required this.id,
    required this.modified,
    required this.sizeBytes,
    required this.userTurns,
    required this.title,
    this.lastPrompt,
    this.provider = 'claude',
  });

  bool get isAgy => provider == 'agy';
  String get shortId => id.length > 8 ? id.substring(0, 8) : id;
  String get tmuxName => '${_prefix(provider)}${provider == 'codex' ? id : shortId}';
}

/// One row of `tmux list-panes -a`.
class _PaneInfo {
  final String session;
  final String windowName;
  final String windowId;
  final int? windowIndex;
  final String paneId;
  final String panePid;
  final String path;
  final bool dead;
  final String command;
  _PaneInfo(this.session, this.windowName, this.windowId, this.windowIndex,
      this.paneId, this.panePid, this.path, this.dead, this.command);
}

/// A tmux window (in [_rcSession]) or a legacy standalone `crc-*` / `arc-*`
/// session hosting `claude/agy --remote-control`.
class _RcProcess {
  /// `crc-<id8>` / `arc-<id8>` — window name, or session name for legacy ones.
  final String tmuxName;
  final String session;
  final String windowId;
  final int? windowIndex;
  final String path;
  final bool exited;
  final bool legacy;
  _RcProcess(this.tmuxName, this.session, this.windowId, this.windowIndex,
      this.path, this.exited, this.legacy);

  /// tmux target for send-keys / capture-pane.
  String get target => legacy ? tmuxName : windowId;
}

/// An agent process that is running right now for this directory (found via
/// `~/.claude/sessions/<pid>.json` or agy's presence lock), wherever it was
/// started — not necessarily by this app.
class _LiveSession {
  final String id;
  final String pid;
  final String provider;
  final String status; // claude: idle / busy / …; empty when unknown
  final _PaneInfo? pane; // null → not inside a (default-server) tmux pane
  _LiveSession(this.id, this.pid, this.provider, this.status, this.pane);

  String get shortId => id.length > 8 ? id.substring(0, 8) : id;
  String get paneLabel =>
      pane == null ? 'pid $pid' : '${pane!.session}:${pane!.windowIndex ?? ''} ${pane!.paneId}';
}

class ClaudeTab extends StatefulWidget {
  const ClaudeTab({super.key});

  @override
  State<ClaudeTab> createState() => _ClaudeTabState();
}

class _ClaudeTabState extends State<ClaudeTab> with AutomaticKeepAliveClientMixin {
  final TextEditingController _pathController = TextEditingController();
  final FocusNode _pathFocus = FocusNode();
  bool _pathFocused = false;
  String _lastKnownPath = '';

  List<ClaudeHistorySession> _sessions = [];
  Map<String, _RcProcess> _rcProcs = {};
  /// Live (running) agent processes for the loaded dir, keyed by session id.
  Map<String, _LiveSession> _live = {};
  /// Total sessions on the server per provider (the list may be truncated).
  int _totalClaude = 0;
  int _totalAgy = 0;
  int _totalCodex = 0;
  bool _showAll = false;
  bool _loading = false;
  bool _reloadPending = false;
  String? _error;
  String _loadedPath = '';
  int? _seenConnId;

  /// Configured agent CLI commands.
  /// Can be a full path, shell alias, or wrapper function defined in .bashrc.
  String _claudeCmd = 'claude';
  String _agyCmd = 'agy';
  String _codexCmd = 'codex';
  bool _skipPermissions = false;

  @override
  bool get wantKeepAlive => true;

  @override
  void initState() {
    super.initState();
    _pathFocus.addListener(() => setState(() => _pathFocused = _pathFocus.hasFocus));
    _pathController.addListener(() => setState(() {}));
    SharedPreferences.getInstance().then((prefs) {
      if (!mounted) return;
      final saved = prefs.getString('claude_cmd');
      final savedAgy = prefs.getString('agy_cmd');
      setState(() {
        if (saved != null && saved.trim().isNotEmpty) _claudeCmd = saved.trim();
        if (savedAgy != null && savedAgy.trim().isNotEmpty) _agyCmd = savedAgy.trim();
        _codexCmd = prefs.getString('codex_cmd') ?? 'codex';
        _skipPermissions = prefs.getBool('claude_rc_skip_perms') ?? false;
      });
    });
  }

  @override
  void dispose() {
    _pathController.dispose();
    _pathFocus.dispose();
    super.dispose();
  }

  // ─── Helpers ───────────────────────────────────────────────────────────────

  static String _sq(String s) => "'${s.replaceAll("'", "'\\''")}'";

  void _snack(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
  }

  void _copyText(String text, [String label = 'Copied']) {
    Clipboard.setData(ClipboardData(text: text));
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(label), duration: const Duration(seconds: 1)),
    );
  }

  String _resolvedPath(AppState state) {
    var path = _pathController.text.trim();
    if (path.isEmpty) path = state.sshService.homeDir;
    path = state.sshService.resolvePath(path);
    if (path.length > 1 && path.endsWith('/')) path = path.substring(0, path.length - 1);
    return path;
  }

  void _syncCurrentPath(AppState state) {
    if (!state.isConnected) return;
    // New connection (first connect, reconnect, or another server).
    final justConnected = _seenConnId != state.connectionId;
    if (justConnected) {
      _seenConnId = state.connectionId;
      // Old server's sessions / RC windows don't apply any more.
      _sessions = [];
      _rcProcs = {};
      _live = {};
      _loadedPath = '';
    }
    if (state.currentPath != _lastKnownPath) {
      _lastKnownPath = state.currentPath;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        _pathController.text = state.currentPath;
        _loadSessions();
      });
    } else if (justConnected) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _loadSessions();
      });
    }
  }

  static String _ago(DateTime t) {
    final d = DateTime.now().difference(t);
    if (d.inSeconds < 60) return 'just now';
    if (d.inMinutes < 60) return '${d.inMinutes}m ago';
    if (d.inHours < 24) return '${d.inHours}h ago';
    if (d.inDays < 30) return '${d.inDays}d ago';
    return '${t.year}-${t.month.toString().padLeft(2, '0')}-${t.day.toString().padLeft(2, '0')}';
  }

  static String _size(int b) {
    if (b < 1024) return '$b B';
    if (b < 1024 * 1024) return '${(b / 1024).toStringAsFixed(0)} KB';
    return '${(b / 1024 / 1024).toStringAsFixed(1)} MB';
  }

  /// Decode a `"key":"value"` fragment grabbed by `grep -o` into its value.
  /// The fragment may be cut short by `cut`, so fall back to a lenient decode.
  static String? _jsonField(String fragment) {
    final idx = fragment.indexOf('":"');
    if (idx < 0) return null;
    var raw = fragment.substring(idx + 3);
    if (raw.endsWith('"')) raw = raw.substring(0, raw.length - 1);
    // Drop a dangling backslash left by truncation.
    while (raw.endsWith('\\')) {
      raw = raw.substring(0, raw.length - 1);
    }
    try {
      return jsonDecode('"$raw"') as String;
    } catch (_) {
      return raw
          .replaceAll(r'\n', ' ')
          .replaceAll(r'\t', ' ')
          .replaceAll(r'\"', '"')
          .replaceAll(r'\\', r'\');
    }
  }

  static String _oneLine(String s) => s.replaceAll(RegExp(r'\s+'), ' ').trim();

  // ─── Remote queries ────────────────────────────────────────────────────────

  /// Lists `~/.claude/projects/<encoded path>/*.jsonl` (newest first) and
  /// Codex rollouts and Antigravity CLI (`~/.gemini/antigravity-cli/conversation_summaries.db`)
  /// sessions for [path].
  String _listScript(String path, int limit) => '''
P=${_sq(path)}
R=\$(cd "\$P" 2>/dev/null && pwd -P) || R="\$P"
LIMIT=$limit
$codexScript
codex_sessions history "\$R" "\$LIMIT"
# Live Claude processes: ~/.claude/sessions/<pid>.json. procStart must match
# /proc/<pid>/stat starttime so a stale file with a reused pid is ignored.
for F in "\$HOME"/.claude/sessions/*.json; do
  [ -f "\$F" ] || continue
  J=\$(cat "\$F" 2>/dev/null)
  pid=\$(printf '%s' "\$J" | grep -oE '"pid":[0-9]+' | head -n1 | cut -d: -f2)
  [ -n "\$pid" ] && [ -r "/proc/\$pid/stat" ] || continue
  ps0=\$(printf '%s' "\$J" | grep -oE '"procStart":"[0-9]+"' | head -n1 | cut -d'"' -f4)
  ps1=\$(sed 's/.*) //' "/proc/\$pid/stat" 2>/dev/null | cut -d' ' -f20)
  [ -z "\$ps0" ] || [ "\$ps0" = "\$ps1" ] || continue
  c=\$(printf '%s' "\$J" | grep -oE '"cwd":"[^"]*"' | head -n1 | cut -d'"' -f4)
  [ "\$c" = "\$P" ] || [ "\$c" = "\$R" ] || [ "\$(cd "\$c" 2>/dev/null && pwd -P)" = "\$R" ] || continue
  sid=\$(printf '%s' "\$J" | grep -oE '"sessionId":"[^"]*"' | head -n1 | cut -d'"' -f4)
  [ -n "\$sid" ] || continue
  tm=\$(printf '%s' "\$J" | grep -oE '"tmux":"[^"]*"' | head -n1 | cut -d'"' -f4)
  pane=""; case "\$tm" in *%*) pane="%\${tm##*%}";; esac
  st=\$(printf '%s' "\$J" | grep -oE '"status":"[^"]*"' | head -n1 | cut -d'"' -f4)
  a=""; q=\$pid; i=0
  while [ -n "\$q" ] && [ "\$q" -gt 1 ] 2>/dev/null && [ \$i -lt 40 ]; do
    a="\$a \$q"; q=\$(sed 's/.*) //' "/proc/\$q/stat" 2>/dev/null | cut -d' ' -f2); i=\$((i+1))
  done
  printf '@@R\\t%s\\t%s\\t%s\\t%s\\tclaude\\t%s\\n' "\$sid" "\$pid" "\$pane" "\$st" "\$a"
done
found=0
for X in "\$R" "\$P"; do
  E=\$(printf '%s' "\$X" | sed 's/[^a-zA-Z0-9]/-/g')
  D="\$HOME/.claude/projects/\$E"
  if [ -d "\$D" ]; then found=1; break; fi
done
if [ \$found = 1 ] && cd "\$D" 2>/dev/null; then
  printf '@@N\\tclaude\\t%s\\n' "\$(ls -- *.jsonl 2>/dev/null | wc -l)"
  ls -t -- *.jsonl 2>/dev/null | head -n "\$LIMIT" | while IFS= read -r f; do
    m=\$(stat -c %Y "\$f" 2>/dev/null || stat -f %m "\$f")
    s=\$(stat -c %s "\$f" 2>/dev/null || stat -f %z "\$f")
    printf '@@S\\t%s\\t%s\\t%s\\t%s\\tclaude\\n' "\${f%.jsonl}" "\$m" "\$s" "\$(grep -c '"type":"user"' "\$f")"
    grep -oE '"customTitle":"([^"\\\\]|\\\\.)*"' "\$f" | tail -n1 | cut -c1-300 | sed 's/^/@@T\\t/'
    grep -oE '"aiTitle":"([^"\\\\]|\\\\.)*"' "\$f" | tail -n1 | cut -c1-300 | sed 's/^/@@A\\t/'
    grep '"type":"summary"' "\$f" | grep -oE '"summary":"([^"\\\\]|\\\\.)*"' | tail -n1 | cut -c1-300 | sed 's/^/@@Y\\t/'
    grep -oE '"lastPrompt":"([^"\\\\]|\\\\.)*"' "\$f" | tail -n1 | cut -c1-300 | sed 's/^/@@L\\t/'
    grep -m8 '"type":"user"' "\$f" | grep -v '"tool_result"' | grep -v '"isMeta":true' \\
      | grep -oE '"(content|text)":"([^"\\\\]|\\\\.)*"' | head -n4 | cut -c1-300 | sed 's/^/@@U\\t/'
  done
fi
if [ -d "\$HOME/.gemini/antigravity-cli" ] && command -v python3 >/dev/null 2>&1; then
  AGY_P="\$P" AGY_R="\$R" AGY_LIMIT="\$LIMIT" python3 - <<'PYEOF' 2>/dev/null
import os, glob, json, sqlite3, datetime

def norm_paths(p):
    out = set()
    if not p:
        return out
    if p.startswith("file://"):
        p = p[7:]
    p = os.path.expanduser(p).rstrip("/")
    if not p:
        return out
    out.add(p)
    try:
        out.add(os.path.realpath(p).rstrip("/"))
    except Exception:
        pass
    return out

targets = norm_paths(os.environ.get("AGY_P", "")) | norm_paths(os.environ.get("AGY_R", ""))
agy_dir = os.path.expanduser("~/.gemini/antigravity-cli")
cid_dirs = {}
live_cids = {}
hist_prompts = {}

# 1. Live running agy processes holding presence/<cid>.lock -> /proc/<pid>/cwd
if os.path.isdir("/proc"):
    for fd in glob.glob("/proc/[0-9]*/fd/*"):
        try:
            target = os.readlink(fd)
        except OSError:
            continue
        if target.endswith(".lock") and "/.gemini/antigravity-cli/presence/" in target:
            cid = os.path.basename(target)[:-5]
            pid = fd.split("/")[2]
            live_cids[cid] = pid
            try:
                cwd = os.readlink(f"/proc/{pid}/cwd")
                cid_dirs.setdefault(cid, set()).update(norm_paths(cwd))
            except OSError:
                pass

# 2. history.jsonl records workspace per prompt (including `agy --continue` in new dirs)
h_path = os.path.join(agy_dir, "history.jsonl")
if os.path.isfile(h_path):
    try:
        with open(h_path, "r", encoding="utf-8", errors="ignore") as f:
            for line in f:
                try:
                    obj = json.loads(line)
                    cid = obj.get("conversationId")
                    ws = obj.get("workspace")
                    disp = (obj.get("display") or "").strip()
                    if cid and ws:
                        wset = norm_paths(ws)
                        cid_dirs.setdefault(cid, set()).update(wset)
                        if disp and not disp.startswith("/") and (wset & targets):
                            hist_prompts[cid] = " ".join(disp.split())[:300]
                except Exception:
                    pass
    except Exception:
        pass

# 3. conversation_summaries.db
db_path = os.path.join(agy_dir, "conversation_summaries.db")
rows = []
if os.path.isfile(db_path):
    try:
        conn = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True, timeout=2.0)
        q = """
        SELECT conversation_id, title, preview, step_count, last_modified_time, workspace_uris
        FROM conversation_summaries
        WHERE parent_conversation_id = ""
        ORDER BY last_modified_time DESC
        LIMIT 100
        """
        rows = conn.execute(q).fetchall()
        conn.close()
    except Exception:
        rows = []

seen_cids = set()
all_items = []
for cid, title, preview, steps, lmt, wuris in rows:
    seen_cids.add(cid)
    try:
        for u in json.loads(wuris):
            cid_dirs.setdefault(cid, set()).update(norm_paths(u))
    except Exception:
        pass
    all_items.append((cid, title or "", preview or "", steps or 0, lmt or ""))

# Live-only conversations first so the collapsed (top-N) list keeps them.
all_items = [(cid, "", "", 1, "") for cid in live_cids if cid not in seen_cids] + all_items

def ancestors(pid):
    out, p = [], str(pid)
    for _ in range(40):
        if not p.isdigit() or int(p) <= 1:
            break
        out.append(p)
        try:
            with open(f"/proc/{p}/stat") as f:
                p = f.read().rsplit(")", 1)[1].split()[1]
        except Exception:
            break
    return " ".join(out)

matched = [it for it in all_items
           if (it[3] > 0 or it[0] in live_cids or it[0] in hist_prompts)
           and (cid_dirs.get(it[0], set()) & targets)]
print(f"@@N\\tagy\\t{len(matched)}")
for cid, *_ in matched:
    if cid in live_cids:
        print(f"@@R\\t{cid}\\t{live_cids[cid]}\\t\\t\\tagy\\t{ancestors(live_cids[cid])}")
try:
    limit = int(os.environ.get("AGY_LIMIT", "100"))
except ValueError:
    limit = 100

for cid, title, preview, steps, lmt in matched[:limit]:
    t_path = os.path.join(agy_dir, "brain", cid, ".system_generated", "logs", "transcript.jsonl")
    db_conv = os.path.join(agy_dir, "conversations", f"{cid}.db")
    size = 0
    mtime = 0
    user_turns = 0
    first_prompt = ""
    last_prompt = ""
    if os.path.isfile(t_path):
        st = os.stat(t_path)
        size = st.st_size
        mtime = int(st.st_mtime)
        try:
            with open(t_path, "r", encoding="utf-8", errors="ignore") as f:
                for line in f:
                    if '"type":"USER_INPUT"' in line:
                        user_turns += 1
                        try:
                            obj = json.loads(line)
                            c = obj.get("content", "")
                            if "<USER_REQUEST>" in c:
                                c = c.split("<USER_REQUEST>", 1)[1].split("</USER_REQUEST>", 1)[0]
                            c = " ".join(c.split()).strip()
                            if c:
                                if not first_prompt:
                                    first_prompt = c[:300]
                                last_prompt = c[:300]
                        except Exception:
                            pass
        except Exception:
            pass
    if os.path.isfile(db_conv):
        st = os.stat(db_conv)
        if size == 0:
            size = st.st_size
        mtime = max(mtime, int(st.st_mtime))
    if cid in live_cids:
        try:
            lck = os.path.join(agy_dir, "presence", f"{cid}.lock")
            if os.path.exists(lck):
                mtime = max(mtime, int(os.stat(lck).st_mtime))
        except Exception:
            pass
    if mtime == 0 and lmt:
        try:
            mtime = int(datetime.datetime.fromisoformat(lmt.split(".")[0]).replace(tzinfo=datetime.timezone.utc).timestamp())
        except Exception:
            pass
    if user_turns == 0:
        user_turns = max(1, steps)
    hp = hist_prompts.get(cid, "")
    if hp:
        last_prompt = hp
    t_str = (title or preview or "").strip()
    if not t_str or t_str.lower() == "test conversation":
        t_str = hp or last_prompt or first_prompt or t_str or "(active agy session)"
    print(f"@@S\\t{cid}\\t{mtime}\\t{size}\\t{user_turns}\\tagy")
    if t_str:
        print('@@T\\t"customTitle":' + json.dumps(t_str[:300]))
    if last_prompt:
        print('@@L\\t"lastPrompt":' + json.dumps(last_prompt[:300]))
PYEOF
fi
''';

  Future<void> _loadSessions() async {
    final state = Provider.of<AppState>(context, listen: false);
    if (!state.isConnected) return;
    if (_loading) {
      _reloadPending = true;
      return;
    }
    final path = _resolvedPath(state);
    if (path != _loadedPath) _showAll = false;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final out = await state.sshService.executeCommandFast(
          _listScript(path, _showAll ? _expandedFetch : _collapsedFetch));
      final panes = await _loadPanes(state);
      if (!mounted) return;
      setState(() {
        _sessions = _parseSessions(out);
        _rcProcs = _rcFromPanes(panes);
        _live = _parseLive(out, panes);
        final totals = _parseTotals(out);
        _totalClaude = totals['claude'] ?? 0;
        _totalAgy = totals['agy'] ?? 0;
        _totalCodex = totals['codex'] ?? 0;
        _loadedPath = path;
      });
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    } finally {
      if (mounted) setState(() => _loading = false);
      if (_reloadPending && mounted) {
        _reloadPending = false;
        _loadSessions();
      }
    }
  }

  List<ClaudeHistorySession> _parseSessions(String out) {
    final result = <ClaudeHistorySession>[];
    String? id;
    DateTime modified = DateTime.now();
    int size = 0, turns = 0;
    String provider = 'claude';
    String? custom, ai, summary, last, firstUser;

    void flush() {
      if (id == null) return;
      final title = custom ?? ai ?? summary ?? firstUser ?? last ?? '(no prompt)';
      result.add(ClaudeHistorySession(
        id: id,
        modified: modified,
        sizeBytes: size,
        userTurns: turns,
        title: _oneLine(title),
        lastPrompt: last == null ? null : _oneLine(last),
        provider: provider,
      ));
    }

    for (final line in const LineSplitter().convert(out)) {
      final tab = line.indexOf('\t');
      if (tab < 0) continue;
      final tag = line.substring(0, tab);
      final rest = line.substring(tab + 1);
      switch (tag) {
        case '@@S':
          flush();
          final p = rest.split('\t');
          id = p.length >= 4 ? p[0] : null;
          modified = DateTime.fromMillisecondsSinceEpoch(
              (int.tryParse(p.length > 1 ? p[1] : '') ?? 0) * 1000);
          size = int.tryParse(p.length > 2 ? p[2] : '') ?? 0;
          turns = int.tryParse(p.length > 3 ? p[3].trim() : '') ?? 0;
          provider = p.length > 4 && p[4].trim().isNotEmpty ? p[4].trim() : 'claude';
          custom = ai = summary = last = firstUser = null;
          break;
        case '@@T':
          custom = _jsonField(rest);
          break;
        case '@@A':
          ai = _jsonField(rest);
          break;
        case '@@Y':
          summary = _jsonField(rest);
          break;
        case '@@L':
          last = _jsonField(rest);
          break;
        case '@@U':
          final v = _jsonField(rest);
          // Skip slash-command / system wrappers like <command-name>…
          if (firstUser == null && v != null && v.trim().isNotEmpty &&
              !v.trimLeft().startsWith('<')) {
            firstUser = v;
          }
          break;
      }
    }
    flush();
    // Sessions with no real user turn (e.g. aborted starts) are just noise.
    return result.where((s) => s.userTurns > 0 || s.title != '(no prompt)').toList();
  }

  Future<List<_PaneInfo>> _loadPanes(AppState state) async {
    final panes = <_PaneInfo>[];
    try {
      final out = await state.sshService.executeCommandFast(
          'tmux list-panes -a -F "#{session_name}|||#{window_name}|||#{window_id}|||#{window_index}|||'
          '#{pane_id}|||#{pane_pid}|||#{pane_current_path}|||#{pane_dead}|||#{pane_current_command}" 2>/dev/null');
      for (final line in const LineSplitter().convert(out)) {
        final p = line.split('|||');
        if (p.length < 9) continue;
        panes.add(_PaneInfo(p[0], p[1], p[2], int.tryParse(p[3]), p[4], p[5].trim(),
            p[6], p[7].trim() == '1', p[8].trim()));
      }
    } catch (_) {}
    return panes;
  }

  Map<String, _RcProcess> _rcFromPanes(List<_PaneInfo> panes) {
    final map = <String, _RcProcess>{};
    for (final p in panes) {
      final inShared = p.session == _rcSession && _isRcSessionName(p.windowName);
      final legacy = !inShared && _isRcSessionName(p.session);
      if (!inShared && !legacy) continue;
      // After claude/agy exits the pane sits in the wrapper shell's `read`,
      // so a bare shell in the foreground means the process is no longer running.
      final exited = p.dead || const {'bash', 'sh', 'zsh'}.contains(p.command);
      final name = inShared ? p.windowName : p.session;
      map.putIfAbsent(name,
          () => _RcProcess(name, p.session, p.windowId, p.windowIndex, p.path, exited, legacy));
    }
    return map;
  }

  /// `@@R\tid\tpid\tpaneHint\tstatus\tprovider\tancestor pids…`
  Map<String, _LiveSession> _parseLive(String out, List<_PaneInfo> panes) {
    final byId = {for (final p in panes) p.paneId: p};
    final byPid = {for (final p in panes) p.panePid: p};
    final map = <String, _LiveSession>{};
    for (final line in const LineSplitter().convert(out)) {
      if (!line.startsWith('@@R\t')) continue;
      final f = line.split('\t');
      if (f.length < 6 || f[1].isEmpty) continue;
      // Prefer the pane Claude recorded; else walk the process's ancestors up
      // to a tmux pane's shell.
      _PaneInfo? pane = byId[f[3].trim()];
      if (pane == null && f.length > 6) {
        for (final a in f[6].trim().split(' ')) {
          pane = byPid[a];
          if (pane != null) break;
        }
      }
      map[f[1]] = _LiveSession(f[1], f[2], f[5].trim(), f[4].trim(), pane);
    }
    return map;
  }

  Map<String, int> _parseTotals(String out) {
    final m = <String, int>{};
    for (final line in const LineSplitter().convert(out)) {
      if (!line.startsWith('@@N\t')) continue;
      final f = line.split('\t');
      if (f.length >= 3) m[f[1]] = int.tryParse(f[2].trim()) ?? 0;
    }
    return m;
  }

  /// RC window/session hosting [live], if it is one of ours.
  bool _isRcPane(_PaneInfo? p) =>
      p != null &&
      ((p.session == _rcSession && _isRcSessionName(p.windowName)) || _isRcSessionName(p.session));

  /// Codex uses its interactive CLI. Only Claude and agy take --remote-control.
  String _agentCommand({String? resumeId, String? name, required String provider}) {
    if (provider == 'codex') {
      return resumeId == null ? _codexCmd : '$_codexCmd resume ${_sq(resumeId)}';
    }
    if (provider == 'agy') {
      final cmd = _agyCmd.isEmpty ? 'agy' : _agyCmd;
      final b = StringBuffer(cmd);
      if (resumeId != null) b.write(' --conversation $resumeId');
      if (_skipPermissions) b.write(' --dangerously-skip-permissions');
      b.write(' --remote-control');
      return b.toString();
    }
    final cmd = _claudeCmd.isEmpty ? 'claude' : _claudeCmd;
    final b = StringBuffer(cmd);
    if (resumeId != null) b.write(' --resume $resumeId');
    if (_skipPermissions) b.write(' --dangerously-skip-permissions');
    b.write(' --remote-control');
    if (name != null && name.trim().isNotEmpty) b.write(' ${_sq(name.trim())}');
    return b.toString();
  }

  /// Start an agent inside a detached tmux session so it keeps running
  /// after this SSH connection drops.
  Future<void> _startRc({
    required String tmuxName,
    required String path,
    String? resumeId,
    String? name,
    required String provider,
  }) async {
    final state = Provider.of<AppState>(context, listen: false);
    if (!state.isConnected) {
      _snack('Not connected');
      return;
    }
    final cliCmd = _agentCommand(resumeId: resumeId, name: name, provider: provider);
    final label = provider;
    // bash -l -i so aliases/functions from .bashrc (custom command) work.
    // Ensure ~/.local/bin is on PATH so ~/.local/bin/agy or claude is found.
    // After the CLI exits, keep the pane open so errors stay readable.
    final inner = 'export PATH="\$HOME/.local/bin:\$PATH"; $cliCmd; echo; echo "[$label exited — press Enter to close]"; read _';
    final shell = 'bash -l -i -c ${_sq(inner)}';
    // One shared session ($_rcSession), one window per agent. Window ids
    // (@N) are used as targets afterwards so renames can't break lookups.
    final command = '''
S=${_sq(_rcSession)}; N=${_sq(tmuxName)}
if tmux list-windows -a -F '#{session_name}|||#{window_name}' 2>/dev/null | grep -qxF "\$S|||\$N" \\
   || tmux has-session -t "=\$N" 2>/dev/null; then echo "@@EXISTS"; exit 0; fi
if tmux has-session -t "=\$S" 2>/dev/null; then
  W=\$(tmux new-window -d -P -F '#{window_id}' -t "=\$S:" -n "\$N" -c ${_sq(path)} ${_sq(shell)})
else
  W=\$(tmux new-session -d -P -F '#{window_id}' -s "\$S" -n "\$N" -x 200 -y 50 -c ${_sq(path)} ${_sq(shell)})
fi
[ -n "\$W" ] || exit 1
tmux set-window-option -t "\$W" automatic-rename off >/dev/null 2>&1
tmux set-window-option -t "\$W" allow-rename off >/dev/null 2>&1
echo "@@OK \$W"
''';
    String? windowId;
    try {
      final out = await state.sshService.executeCommandFast(command);
      if (out.contains('@@EXISTS')) {
        _snack('Already running in tmux "$tmuxName"');
      } else if (out.contains('@@OK')) {
        windowId = RegExp(r'@@OK (@\d+)').firstMatch(out)?.group(1);
        _snack('$label starting in tmux "$_rcSession:$tmuxName"');
      } else {
        _snack('Failed to start tmux session${out.trim().isEmpty ? "" : ": ${out.trim()}"}');
        return;
      }
    } catch (e) {
      _snack('Error: $e');
      return;
    }
    await _loadSessions();
    if (!mounted) return;
    // Give the process a moment to connect, then show its screen (URL / prompts).
    await Future.delayed(const Duration(seconds: 3));
    if (!mounted) return;
    final proc = _rcProcs[tmuxName];
    if (proc != null) {
      _showRcPeek(proc);
    } else if (windowId != null) {
      _showPeek(windowId, '$_rcSession:$tmuxName', () => _attachTo(_rcSession));
    }
  }

  /// Turn on Remote Control in an already-running interactive Claude by typing
  /// `/rc` into its tmux pane.
  Future<void> _sendRc(_LiveSession l) async {
    final pane = l.pane;
    if (pane == null) return;
    final state = Provider.of<AppState>(context, listen: false);
    if (l.status == 'busy') {
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Claude is busy'),
          content: Text('Session ${l.shortId} is working right now. /rc will be typed into '
              'its prompt (${l.paneLabel}) and run once it is free. Continue?'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
            FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Send /rc')),
          ],
        ),
      );
      if (ok != true) return;
    }
    try {
      // Literal text first, Enter after a beat so the slash-command picker
      // has settled on /rc.
      await state.sshService.executeCommandFast(
          'tmux send-keys -t ${_sq(pane.paneId)} -l /rc && sleep 0.4 && '
          'tmux send-keys -t ${_sq(pane.paneId)} Enter');
      _snack('Sent /rc to ${l.paneLabel}');
    } catch (e) {
      _snack('Error: $e');
      return;
    }
    await Future.delayed(const Duration(seconds: 2));
    if (mounted) _showLivePeek(l);
  }

  Future<void> _stopRc(_RcProcess proc) async {
    final state = Provider.of<AppState>(context, listen: false);
    final tmuxName = proc.legacy ? proc.tmuxName : '$_rcSession:${proc.tmuxName}';
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Stop agent?'),
        content: Text('Kills tmux ${proc.legacy ? "session" : "window"} "$tmuxName" and the process in it. '
            'The conversation history is kept and can be started again.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Colors.red),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Stop'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    try {
      // Ctrl-C twice lets the process exit cleanly before the session is killed.
      final t = _sq(proc.target);
      await state.sshService.executeCommandFast(
          'tmux send-keys -t $t C-c 2>/dev/null; sleep 0.3; '
          'tmux send-keys -t $t C-c 2>/dev/null; sleep 0.5; '
          '${proc.legacy ? "tmux kill-session -t $t" : "tmux kill-window -t $t"} 2>/dev/null; true');
    } catch (e) {
      _snack('Error: $e');
    }
    await _loadSessions();
  }

  Future<String> _capture(String target) async {
    final state = Provider.of<AppState>(context, listen: false);
    return state.sshService.executeCommandFast(
        'tmux capture-pane -p -J -t ${_sq(target)} -S -300 2>&1');
  }

  static String? _extractUrl(String text) {
    final matches = RegExp(r'https://(?:claude\.ai/code/|[A-Za-z0-9.\-]*antigravity[A-Za-z0-9.\-]*/)[A-Za-z0-9_\-/?=&.%]+')
        .allMatches(text);
    return matches.isEmpty ? null : matches.last.group(0);
  }

  void _attachTo(String session, {int? windowIndex, String? paneId}) {
    final state = Provider.of<AppState>(context, listen: false);
    Navigator.of(context).push(MaterialPageRoute(
      builder: (_) => TmuxSessionPage(
        sessionName: session,
        state: state,
        initialWindowIndex: windowIndex,
        initialPaneIdToFocus: paneId,
      ),
    )).then((_) {
      if (mounted) _loadSessions();
    });
  }

  void _attachRc(_RcProcess p) => _attachTo(p.session, windowIndex: p.windowIndex);

  void _attachLive(_LiveSession l) {
    final pane = l.pane;
    if (pane == null) return;
    _attachTo(pane.session, windowIndex: pane.windowIndex, paneId: pane.paneId);
  }

  // ─── Dialogs ───────────────────────────────────────────────────────────────

  Future<void> _showPeek(String target, String title, VoidCallback onAttach) async {
    await showDialog<void>(
      context: context,
      builder: (ctx) => _PeekDialog(
        tmuxName: title,
        capture: () => _capture(target),
        extractUrl: _extractUrl,
        onCopy: (t) => _copyText(t, 'URL copied'),
        onAttach: () {
          Navigator.pop(ctx);
          onAttach();
        },
      ),
    );
  }

  void _showRcPeek(_RcProcess p) => _showPeek(
      p.target, p.legacy ? p.tmuxName : '$_rcSession:${p.tmuxName}', () => _attachRc(p));

  void _showLivePeek(_LiveSession l) {
    final pane = l.pane;
    if (pane == null) return;
    _showPeek(pane.paneId, l.paneLabel, () => _attachLive(l));
  }

  /// Long-press / default action for a history card: reuse a live Claude via
  /// /rc when possible, otherwise resume it in a new RC window.
  void _quickStart(ClaudeHistorySession s) {
    final live = _live[s.id];
    if (_rcProcs[s.tmuxName] != null) return;
    if (live != null && live.pane != null && live.provider == 'claude' && !_isRcPane(live.pane)) {
      _sendRc(live);
    } else if (live != null) {
      _showSessionSheet(s); // running somewhere we can't drive — let the user decide
    } else {
      _startRc(tmuxName: s.tmuxName, path: _loadedPath, resumeId: s.id, provider: s.provider);
    }
  }

  Future<void> _showSessionSheet(ClaudeHistorySession s) async {
    final proc = _rcProcs[s.tmuxName];
    final running = proc != null;
    // Running elsewhere (not one of our RC windows).
    final live = running ? null : _live[s.id];
    final livePane = live?.pane;
    final canSendRc = live != null && livePane != null && live.provider == 'claude' && !_isRcPane(livePane);
    final codex = s.provider == 'codex';
    final baseCmd = codex ? _codexCmd : s.isAgy
        ? (_agyCmd.isEmpty ? 'agy' : _agyCmd)
        : (_claudeCmd.isEmpty ? 'claude' : _claudeCmd);
    final flag = codex ? 'resume' : s.isAgy ? '--conversation' : '--resume';
    final resumeCmd = 'cd ${_sq(_loadedPath)} && $baseCmd $flag ${s.id}';
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(s.title,
                        maxLines: 3,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(ctx).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.bold)),
                  ),
                  if (s.provider != 'claude') ...[
                    const SizedBox(width: 8),
                    _providerBadge(s),
                  ],
                ],
              ),
              const SizedBox(height: 4),
              Text('${s.id}\n${_ago(s.modified)} · ${s.userTurns} msgs · ${_size(s.sizeBytes)}',
                  style: const TextStyle(fontSize: 12, color: Colors.grey, fontFamily: 'monospace')),
              if (s.lastPrompt != null && s.lastPrompt != s.title) ...[
                const SizedBox(height: 8),
                Text('Last: ${s.lastPrompt}',
                    maxLines: 3, overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 13)),
              ],
              const SizedBox(height: 8),
              const Divider(),
              ListTile(
                leading: const Icon(Icons.chat_bubble_outline, color: AppTheme.primaryBlue),
                title: const Text('Open chat'),
                subtitle: Text(codex && _live[s.id]?.pane == null
                    ? 'Read-only until a Codex pane is identified'
                    : running || live != null
                    ? 'Read and reply in the CHAT tab'
                    : 'Read-only until it is started'),
                onTap: () {
                  Navigator.pop(ctx);
                  context.read<AppState>().openChat(s.id, s.title, provider: s.provider);
                },
              ),
              if (live != null) ...[
                if (canSendRc)
                  ListTile(
                    leading: const Icon(Icons.cast_connected, color: AppTheme.primaryBlue),
                    title: const Text('Enable Remote Control here (/rc)'),
                    subtitle: Text('Running in tmux ${live.paneLabel}'
                        '${live.status.isEmpty ? "" : " · ${live.status}"} — types /rc into it'),
                    onTap: () {
                      Navigator.pop(ctx);
                      _sendRc(live);
                    },
                  )
                else
                  ListTile(
                    leading: const Icon(Icons.info_outline, color: Colors.orange),
                    title: const Text('Already running'),
                    subtitle: Text(livePane == null
                        ? 'pid ${live.pid}, outside tmux — /rc can\'t be sent from here'
                        : 'tmux ${live.paneLabel}'),
                  ),
                if (livePane != null) ...[
                  ListTile(
                    leading: const Icon(Icons.qr_code_2),
                    title: const Text('Show screen'),
                    onTap: () {
                      Navigator.pop(ctx);
                      _showLivePeek(live);
                    },
                  ),
                  ListTile(
                    leading: const Icon(Icons.terminal),
                    title: const Text('Attach terminal'),
                    subtitle: Text(live.paneLabel),
                    onTap: () {
                      Navigator.pop(ctx);
                      _attachLive(live);
                    },
                  ),
                ],
              ],
              if (!running && !(codex && live?.pane != null))
                ListTile(
                  leading: Icon(Icons.play_circle_outline,
                      color: live == null ? AppTheme.primaryBlue : Colors.grey),
                  title: Text(codex ? 'Resume Codex in tmux' : live == null
                      ? 'Start in Remote Control'
                      : 'Start a second copy in Remote Control'),
                  subtitle: Text(live == null
                      ? '$baseCmd $flag ${s.shortId}…${codex ? '' : ' --remote-control'}  (tmux: $_rcSession:${s.tmuxName})'
                      : 'The running one keeps going — both would write to this conversation'),
                  onTap: () {
                    Navigator.pop(ctx);
                    _startRc(tmuxName: s.tmuxName, path: _loadedPath, resumeId: s.id, provider: s.provider);
                  },
                )
              else if (proc != null) ...[
                ListTile(
                  leading: const Icon(Icons.qr_code_2),
                  title: const Text('Show status / session URL'),
                  onTap: () {
                    Navigator.pop(ctx);
                    _showRcPeek(proc);
                  },
                ),
                ListTile(
                  leading: const Icon(Icons.terminal),
                  title: const Text('Attach terminal'),
                  subtitle: const Text('Answer prompts or type locally'),
                  onTap: () {
                    Navigator.pop(ctx);
                    _attachRc(proc);
                  },
                ),
                ListTile(
                  leading: const Icon(Icons.stop_circle_outlined, color: Colors.red),
                  title: const Text('Stop agent'),
                  onTap: () {
                    Navigator.pop(ctx);
                    _stopRc(proc);
                  },
                ),
              ],
              ListTile(
                leading: const Icon(Icons.copy),
                title: const Text('Copy resume command'),
                onTap: () {
                  Navigator.pop(ctx);
                  _copyText(resumeCmd);
                },
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _showNewRcDialog() async {
    final state = Provider.of<AppState>(context, listen: false);
    if (!state.isConnected) {
      _snack('Not connected');
      return;
    }
    final path = _resolvedPath(state);
    final nameCtrl = TextEditingController();
    final providers = _sessions.map((s) => s.provider).toSet();
    var provider = providers.length == 1 ? providers.single : 'claude';
    final res = await showDialog<Map<String, dynamic>>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) => AlertDialog(
          title: const Text('New agent session'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(path, style: const TextStyle(fontFamily: 'monospace', fontSize: 12)),
              const SizedBox(height: 12),
              DropdownButton<String>(
                isExpanded: true,
                value: provider,
                items: const [
                  DropdownMenuItem(value: 'claude', child: Text('Claude')),
                  DropdownMenuItem(value: 'agy', child: Text('Antigravity (agy)')),
                  DropdownMenuItem(value: 'codex', child: Text('Codex')),
                ],
                onChanged: (v) => setDialogState(() => provider = v!),
              ),
              if (provider == 'claude') ...[
                const SizedBox(height: 12),
                TextField(
                  controller: nameCtrl,
                  autofocus: true,
                  decoration: const InputDecoration(
                    labelText: 'Session name (optional)',
                    helperText: 'Shown in the Claude app session list',
                  ),
                  onSubmitted: (v) => Navigator.pop(ctx, {'name': v}),
                ),
              ],
            ],
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, {'name': nameCtrl.text}),
              child: const Text('Start'),
            ),
          ],
        ),
      ),
    );
    nameCtrl.dispose();
    if (res == null || !mounted) return;
    final name = res['name'] as String?;
    final stamp = DateTime.now().millisecondsSinceEpoch.toRadixString(36);
    final prefix = _prefix(provider);
    await _startRc(tmuxName: '${prefix}new-$stamp', path: path, name: name, provider: provider);
  }

  Future<void> _showSettingsDialog() async {
    final ctrl = TextEditingController(text: _claudeCmd);
    final agyCtrl = TextEditingController(text: _agyCmd);
    final codexCtrl = TextEditingController(text: _codexCmd);
    bool skip = _skipPermissions;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) => AlertDialog(
          title: const Text('CLI Commands'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                TextField(
                  controller: ctrl,
                  autofocus: true,
                  onChanged: (_) => setDialogState(() {}),
                  decoration: const InputDecoration(
                    hintText: 'claude',
                    labelText: 'Claude command / alias / path',
                    helperText: 'Alias or function from .bashrc is supported',
                  ),
                ),
                const SizedBox(height: 8),
                TextField(
                  controller: agyCtrl,
                  onChanged: (_) => setDialogState(() {}),
                  decoration: const InputDecoration(
                    hintText: 'agy',
                    labelText: 'Antigravity (agy) command / path',
                  ),
                ),
                const SizedBox(height: 8),
                TextField(
                  controller: codexCtrl,
                  onChanged: (_) => setDialogState(() {}),
                  decoration: const InputDecoration(
                    hintText: 'codex',
                    labelText: 'Codex command / path',
                  ),
                ),
                CheckboxListTile(
                  contentPadding: EdgeInsets.zero,
                  value: skip,
                  onChanged: (v) => setDialogState(() => skip = v ?? false),
                  title: const Text('--dangerously-skip-permissions'),
                  subtitle: const Text('Claude and Antigravity only'),
                ),
                const SizedBox(height: 4),
                const Text('Resume commands:', style: TextStyle(fontSize: 11, color: Colors.grey)),
                const SizedBox(height: 4),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(8),
                  decoration: BoxDecoration(
                    color: Colors.black12,
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: SelectableText(
                    () {
                      final cmd = ctrl.text.trim().isEmpty ? 'claude' : ctrl.text.trim();
                      final acmd = agyCtrl.text.trim().isEmpty ? 'agy' : agyCtrl.text.trim();
                      final cc = codexCtrl.text.trim().isEmpty ? 'codex' : codexCtrl.text.trim();
                      final sp = skip ? ' --dangerously-skip-permissions' : '';
                      return '$cmd --resume <id>$sp --remote-control\n'
                          '$acmd --conversation <id>$sp --remote-control\n$cc resume <id>';
                    }(),
                    style: const TextStyle(fontFamily: 'monospace', fontSize: 11),
                  ),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
            FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Save')),
          ],
        ),
      ),
    );
    final cmd = ctrl.text.trim();
    final acmd = agyCtrl.text.trim();
    ctrl.dispose();
    agyCtrl.dispose();
    final cc = codexCtrl.text.trim();
    codexCtrl.dispose();
    if (ok != true || !mounted) return;
    setState(() {
      if (cmd.isNotEmpty) _claudeCmd = cmd;
      _codexCmd = cc.isEmpty ? 'codex' : cc;
      if (acmd.isNotEmpty) _agyCmd = acmd;
      _skipPermissions = skip;
    });
    final prefs = await SharedPreferences.getInstance();
    if (cmd.isNotEmpty) await prefs.setString('claude_cmd', cmd);
    if (acmd.isNotEmpty) await prefs.setString('agy_cmd', acmd);
    await prefs.setString('codex_cmd', _codexCmd);
    await prefs.setBool('claude_rc_skip_perms', skip);
  }

  // ─── UI ────────────────────────────────────────────────────────────────────

  Widget _buildPathBar(AppState state) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      child: Row(children: [
        Expanded(
          child: LayoutBuilder(
            builder: (context, constraints) {
              final style = Theme.of(context).textTheme.bodyMedium!.copyWith(fontSize: 14);
              // prefixIcon=48, internal content padding≈12 each side
              const textStart = 60.0;
              const textEnd = 12.0;
              final availableWidth = constraints.maxWidth - textStart - textEnd;
              final truncated = !_pathFocused
                  ? truncateLeft(_pathController.text, availableWidth, style)
                  : _pathController.text;
              return Stack(
                children: [
                  TextField(
                    controller: _pathController,
                    focusNode: _pathFocus,
                    textAlignVertical: TextAlignVertical.top,
                    maxLines: 1,
                    style: _pathFocused ? style : style.copyWith(color: Colors.transparent),
                    onSubmitted: (v) {
                      state.setCurrentPath(state.sshService.resolvePath(v.trim()));
                      _loadSessions();
                    },
                    decoration: InputDecoration(
                      hintText: _pathController.text.isEmpty ? 'Project path' : null,
                      prefixIcon: IconButton(
                        icon: const Icon(Icons.folder_open),
                        onPressed: () async {
                          final path = await showDialog<String>(
                            context: context,
                            builder: (c) => RemotePathPickerDialog(
                              initialPath: _pathController.text,
                              foldersOnly: true,
                            ),
                          );
                          if (path != null) {
                            _pathController.text = path;
                            state.setCurrentPath(path);
                            _loadSessions();
                          }
                        },
                      ),
                      contentPadding: const EdgeInsets.symmetric(vertical: 0),
                    ),
                  ),
                  if (!_pathFocused && _pathController.text.isNotEmpty)
                    Positioned(
                      left: textStart,
                      top: 0,
                      bottom: 0,
                      right: textEnd,
                      child: IgnorePointer(
                        child: Align(
                          alignment: Alignment.centerLeft,
                          child: Text(truncated,
                              maxLines: 1, overflow: TextOverflow.clip, style: style),
                        ),
                      ),
                    ),
                ],
              );
            },
          ),
        ),
        const SizedBox(width: 8),
        ElevatedButton.icon(
          onPressed: state.isConnected ? _showNewRcDialog : null,
          icon: const Icon(Icons.add, size: 18),
          label: const Text('New'),
        ),
      ]),
    );
  }

  Widget _providerBadge(ClaudeHistorySession s) {
    final color = s.isAgy ? Colors.deepPurpleAccent : AppTheme.primaryBlue;
    final label = s.isAgy ? 'AGY' : 'CODEX';
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.15),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(
        label,
        style: TextStyle(fontSize: 10, color: color, fontWeight: FontWeight.w700),
      ),
    );
  }

  Widget _rcBadge(_RcProcess p) {
    final color = p.exited ? Colors.orange : Colors.green;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.15),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Row(mainAxisSize: MainAxisSize.min, children: [
        Icon(p.exited ? Icons.error_outline : Icons.cast_connected, size: 12, color: color),
        const SizedBox(width: 4),
        Text(p.exited ? 'exited' : p.tmuxName.startsWith(_codexPrefix) ? 'Codex' : 'RC', style: TextStyle(fontSize: 11, color: color, fontWeight: FontWeight.bold)),
      ]),
    );
  }

  Widget _liveBadge(_LiveSession l) {
    const color = Colors.teal;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.15),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Row(mainAxisSize: MainAxisSize.min, children: [
        const Icon(Icons.circle, size: 8, color: color),
        const SizedBox(width: 4),
        Text(l.status == 'busy' ? 'busy' : 'live',
            style: const TextStyle(fontSize: 11, color: color, fontWeight: FontWeight.bold)),
      ]),
    );
  }

  Widget _buildSessionCard(ClaudeHistorySession s) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final proc = _rcProcs[s.tmuxName];
    final live = proc == null ? _live[s.id] : null;
    return Card(
      margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
      elevation: 0,
      color: isDark ? AppTheme.surfaceDark : AppTheme.surfaceLight,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(
          color: proc != null
              ? AppTheme.primaryBlue
              : live != null
                  ? Colors.teal
                  : (isDark ? AppTheme.borderDark : AppTheme.borderLight),
        ),
      ),
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: () => _showSessionSheet(s),
        onLongPress: proc == null ? () => _quickStart(s) : null,
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Expanded(
                child: Text(s.title,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontWeight: FontWeight.w600,
                      color: isDark ? AppTheme.textPrimaryDark : AppTheme.textPrimaryLight,
                    )),
              ),
              if (s.provider != 'claude') ...[const SizedBox(width: 6), _providerBadge(s)],
              if (proc != null) ...[const SizedBox(width: 6), _rcBadge(proc)],
              if (live != null) ...[const SizedBox(width: 6), _liveBadge(live)],
            ]),
            const SizedBox(height: 6),
            Text('${s.shortId} · ${_ago(s.modified)} · ${s.userTurns} msgs · ${_size(s.sizeBytes)}',
                style: const TextStyle(fontSize: 11, color: Colors.grey, fontFamily: 'monospace')),
          ]),
        ),
      ),
    );
  }

  Widget _buildBody(AppState state) {
    if (!state.isConnected) {
      return const Center(child: Text('Not connected', style: TextStyle(color: Colors.grey)));
    }
    if (_error != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            Text(_error!, style: const TextStyle(color: Colors.red)),
            const SizedBox(height: 12),
            OutlinedButton(onPressed: _loadSessions, child: const Text('Retry')),
          ]),
        ),
      );
    }
    // RC tmux sessions not tied to a listed history entry (new sessions, or
    // started from another directory).
    final listed = _sessions.map((s) => s.tmuxName).toSet();
    final others = _rcProcs.values.where((p) => !listed.contains(p.tmuxName)).toList();
    final agySessions = _sessions.where((s) => s.isAgy).toList();
    final claudeSessions = _sessions.where((s) => s.provider == 'claude').toList();
    final codexSessions = _sessions.where((s) => s.provider == 'codex').toList();
    // Live processes in this dir with no card (not yet written / outside the
    // top-N) and not already one of our RC windows.
    final listedIds = _sessions.map((s) => s.id).toSet();
    final liveOthers = _live.values
        .where((l) => !listedIds.contains(l.id) && !_isRcPane(l.pane))
        .toList();

    final children = <Widget>[];
    if (others.isNotEmpty) {
      children.add(_sectionHeader('Active tmux agents'));
      for (final p in others) {
        children.add(ListTile(
          dense: true,
          leading: _rcBadge(p),
          title: Text(p.tmuxName, style: const TextStyle(fontFamily: 'monospace')),
          subtitle: Text(p.path, maxLines: 1, overflow: TextOverflow.ellipsis),
          onTap: () => _showRcPeek(p),
          trailing: Row(mainAxisSize: MainAxisSize.min, children: [
            IconButton(
              icon: const Icon(Icons.terminal, size: 20),
              tooltip: 'Attach',
              onPressed: () => _attachRc(p),
            ),
            IconButton(
              icon: const Icon(Icons.stop_circle_outlined, size: 20, color: Colors.red),
              tooltip: 'Stop',
              onPressed: () => _stopRc(p),
            ),
          ]),
        ));
      }
    }
    if (liveOthers.isNotEmpty) {
      children.add(_sectionHeader('Running here'));
      for (final l in liveOthers) {
        final canRc = l.pane != null && l.provider == 'claude';
        children.add(ListTile(
          dense: true,
          leading: _liveBadge(l),
          title: Text('${l.provider} ${l.shortId}',
              style: const TextStyle(fontFamily: 'monospace')),
          subtitle: Text(l.pane == null ? 'pid ${l.pid} (outside tmux)' : 'tmux ${l.paneLabel}',
              maxLines: 1, overflow: TextOverflow.ellipsis),
          onTap: l.pane == null ? null : () => _showLivePeek(l),
          trailing: Row(mainAxisSize: MainAxisSize.min, children: [
            IconButton(
              icon: const Icon(Icons.chat_bubble_outline, size: 20),
              tooltip: 'Open chat',
              onPressed: () => context
                  .read<AppState>()
                  .openChat(l.id, '${l.provider} ${l.shortId}', provider: l.provider),
            ),
            if (canRc)
              IconButton(
                icon: const Icon(Icons.cast_connected, size: 20, color: AppTheme.primaryBlue),
                tooltip: 'Enable Remote Control (/rc)',
                onPressed: () => _sendRc(l),
              ),
            if (l.pane != null)
              IconButton(
                icon: const Icon(Icons.terminal, size: 20),
                tooltip: 'Attach',
                onPressed: () => _attachLive(l),
              ),
          ]),
        ));
      }
    }
    if (claudeSessions.isNotEmpty || _sessions.isEmpty) {
      final total = _showAll ? claudeSessions.length : _totalClaude;
      children.add(_sectionHeader(
          '${agySessions.isNotEmpty || codexSessions.isNotEmpty ? "Claude" : "History"}${claudeSessions.isEmpty ? "" : " ($total)"}'));
      if (_sessions.isEmpty && !_loading) {
        children.add(Padding(
          padding: const EdgeInsets.all(24),
          child: Text(
            'No Claude, Codex or Antigravity sessions found for\n${_loadedPath.isEmpty ? _pathController.text : _loadedPath}\n\n'
            'Tap "New" to start one in tmux.',
            textAlign: TextAlign.center,
            style: const TextStyle(color: Colors.grey),
          ),
        ));
      }
      children.addAll(_visible(claudeSessions).map(_buildSessionCard));
      children.addAll(_moreButton(claudeSessions.length, _totalClaude));
    }
    if (codexSessions.isNotEmpty) {
      children.add(_sectionHeader('Codex (${_showAll ? codexSessions.length : _totalCodex})'));
      children.addAll(_visible(codexSessions).map(_buildSessionCard));
      children.addAll(_moreButton(codexSessions.length, _totalCodex));
    }
    if (agySessions.isNotEmpty) {
      children.add(_sectionHeader('Antigravity (${_showAll ? agySessions.length : _totalAgy})'));
      children.addAll(_visible(agySessions).map(_buildSessionCard));
      children.addAll(_moreButton(agySessions.length, _totalAgy));
    }
    children.add(const SizedBox(height: 24));

    return RefreshIndicator(
      onRefresh: _loadSessions,
      child: ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        children: children,
      ),
    );
  }

  /// Collapsed: newest [_collapsedCount], plus any with a live / RC process.
  List<ClaudeHistorySession> _visible(List<ClaudeHistorySession> list) {
    if (_showAll) return list;
    return [
      for (var i = 0; i < list.length; i++)
        if (i < _collapsedCount || _live.containsKey(list[i].id) || _rcProcs.containsKey(list[i].tmuxName))
          list[i],
    ];
  }

  List<Widget> _moreButton(int loaded, int total) {
    if (_showAll) {
      if (loaded <= _collapsedCount) return const [];
      return [
        Center(
          child: TextButton.icon(
            onPressed: () => setState(() => _showAll = false),
            icon: const Icon(Icons.expand_less, size: 18),
            label: Text('Show recent $_collapsedCount'),
          ),
        ),
      ];
    }
    if (loaded <= _collapsedCount && total <= loaded) return const [];
    return [
      Center(
        child: TextButton.icon(
          onPressed: _loading
              ? null
              : () {
                  setState(() => _showAll = true);
                  _loadSessions();
                },
          icon: const Icon(Icons.expand_more, size: 18),
          label: Text('Show all${total > 0 ? " ($total)" : ""}'),
        ),
      ),
    ];
  }

  Widget _sectionHeader(String text) => Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
        child: Text(text.toUpperCase(),
            style: const TextStyle(
                fontSize: 11, fontWeight: FontWeight.bold, letterSpacing: 1, color: Colors.grey)),
      );

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final state = Provider.of<AppState>(context);
    _syncCurrentPath(state);

    return Scaffold(
      appBar: AppBar(
        title: const Text('Agent Sessions'),
        actions: [
          IconButton(
            icon: _loading
                ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                : const Icon(Icons.refresh, size: 20),
            onPressed: _loading ? null : _loadSessions,
            tooltip: 'Refresh',
          ),
          IconButton(
            icon: const Icon(Icons.settings, size: 20),
            onPressed: _showSettingsDialog,
            tooltip: 'Agent commands ($_claudeCmd / $_agyCmd / $_codexCmd)',
          ),
          const ThemeSwitchButton(),
          const ConnectionButton(),
        ],
        bottom: PreferredSize(
          preferredSize: const Size.fromHeight(60),
          child: _buildPathBar(state),
        ),
      ),
      body: GestureDetector(
        onTap: () => FocusScope.of(context).unfocus(),
        behavior: HitTestBehavior.translucent,
        child: _buildBody(state),
      ),
    );
  }
}

/// Shows the tail of the tmux pane running claude, plus the session URL if
/// claude printed one. Auto-refreshes every 2 seconds.
class _PeekDialog extends StatefulWidget {
  final String tmuxName;
  final Future<String> Function() capture;
  final String? Function(String) extractUrl;
  final void Function(String) onCopy;
  final VoidCallback onAttach;

  const _PeekDialog({
    required this.tmuxName,
    required this.capture,
    required this.extractUrl,
    required this.onCopy,
    required this.onAttach,
  });

  @override
  State<_PeekDialog> createState() => _PeekDialogState();
}

class _PeekDialogState extends State<_PeekDialog> {
  String _text = '';
  Timer? _timer;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _refresh();
    _timer = Timer.periodic(const Duration(seconds: 2), (_) => _refresh());
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  Future<void> _refresh() async {
    if (_busy) return;
    _busy = true;
    try {
      final t = await widget.capture();
      if (mounted) setState(() => _text = t.trimRight());
    } catch (e) {
      if (mounted) setState(() => _text = 'Error: $e');
    } finally {
      _busy = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final url = widget.extractUrl(_text);
    final lines = _text.split('\n');
    final tail = lines.length > 40 ? lines.sublist(lines.length - 40).join('\n') : _text;
    return AlertDialog(
      title: Text(widget.tmuxName, style: const TextStyle(fontFamily: 'monospace', fontSize: 16)),
      content: SizedBox(
        width: double.maxFinite,
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          if (url != null)
            InkWell(
              onTap: () => widget.onCopy(url),
              child: Row(children: [
                const Icon(Icons.link, size: 18, color: AppTheme.primaryBlue),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(url,
                      style: const TextStyle(color: AppTheme.primaryBlue, fontSize: 12),
                      maxLines: 2, overflow: TextOverflow.ellipsis),
                ),
                const Icon(Icons.copy, size: 16),
              ]),
            )
          else
            const Text(
              'Attach to answer prompts or start chatting in the terminal.',
              style: TextStyle(fontSize: 12, color: Colors.grey),
            ),
          const SizedBox(height: 8),
          Flexible(
            child: Container(
              width: double.infinity,
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                color: Colors.black,
                borderRadius: BorderRadius.circular(8),
              ),
              child: SingleChildScrollView(
                reverse: true,
                scrollDirection: Axis.vertical,
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Text(
                    tail.isEmpty ? '…' : tail,
                    style: const TextStyle(
                        fontFamily: 'monospace', fontSize: 10, color: Colors.white70, height: 1.2),
                  ),
                ),
              ),
            ),
          ),
        ]),
      ),
      actions: [
        TextButton(onPressed: widget.onAttach, child: const Text('Attach')),
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('Close')),
      ],
    );
  }
}

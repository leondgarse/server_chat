import 'package:shared_preferences/shared_preferences.dart';

/// Shared tmux session that hosts every agent started by the app, one window
/// each.
const String agentTmuxSession = 'agent-rc';

String _sq(String s) => "'${s.replaceAll("'", "'\\''")}'";

/// CLI commands from the AGENT settings: a path, or an alias / function from
/// .bashrc.
class AgentCommands {
  final String claude;
  final String agy;
  final String codex;
  final bool skipPermissions;
  const AgentCommands({this.claude = '', this.agy = '', this.codex = '', this.skipPermissions = false});

  static Future<AgentCommands> load() async {
    final prefs = await SharedPreferences.getInstance();
    return AgentCommands(
      claude: prefs.getString('claude_cmd')?.trim() ?? '',
      agy: prefs.getString('agy_cmd')?.trim() ?? '',
      codex: prefs.getString('codex_cmd')?.trim() ?? '',
      skipPermissions: prefs.getBool('claude_rc_skip_perms') ?? false,
    );
  }

  /// Codex uses its interactive CLI. Only Claude and agy take --remote-control.
  String build(String provider, {String? resumeId, String? name, bool remoteControl = true}) {
    if (provider == 'codex') {
      final cmd = codex.isEmpty ? 'codex' : codex;
      return resumeId == null ? cmd : '$cmd resume ${_sq(resumeId)}';
    }
    final isAgy = provider == 'agy';
    final title = name?.trim() ?? '';
    return [
      isAgy ? (agy.isEmpty ? 'agy' : agy) : (claude.isEmpty ? 'claude' : claude),
      if (resumeId != null) '${isAgy ? '--conversation' : '--resume'} $resumeId',
      if (skipPermissions) '--dangerously-skip-permissions',
      if (remoteControl) '--remote-control',
      if (remoteControl && !isAgy && title.isNotEmpty) _sq(title),
    ].join(' ');
  }
}

/// Window name for a session. Those without Remote Control get their own
/// prefix, so AGENT doesn't show them as Remote Control.
String agentWindowName(String provider, String id, {bool remoteControl = true}) {
  if (provider == 'codex') return 'codex-$id';
  final short = id.length > 8 ? id.substring(0, 8) : id;
  return '${!remoteControl ? 'chat' : provider == 'agy' ? 'arc' : 'crc'}-$short';
}

/// Where an agent was started. [existed]: it was already running there.
typedef AgentWindow = ({String id, int? index, bool existed});

/// Starts [cliCommand] in a detached tmux window named [window], so it keeps
/// running after the SSH connection drops. Windows of an agent that has exited
/// are replaced; a running one under [window] or [otherNames] is returned.
Future<AgentWindow> startAgentWindow(
  Future<String> Function(String script) run, {
  required String cliCommand,
  required String label,
  required String window,
  required String path,
  List<String> otherNames = const [],
}) async {
  // bash -l -i so aliases/functions from .bashrc (custom command) work.
  // After the CLI exits, keep the pane open so errors stay readable.
  final inner = 'export PATH="\$HOME/.local/bin:\$PATH"; $cliCommand; '
      'echo; echo "[$label exited — press Enter to close]"; read _';
  final shell = 'bash -l -i -c ${_sq(inner)}';
  // Window ids (@N) are used as targets afterwards so renames can't break
  // lookups. A session named like the window is the layout of old versions.
  final out = await run('''(
S=${_sq(agentTmuxSession)}; N=${_sq(window)}
if ! command -v tmux >/dev/null 2>&1; then echo "@@ERR tmux is not installed on the server"; exit 0; fi
if ! cd ${_sq(path)} 2>/dev/null; then echo "@@ERR the folder no longer exists"; exit 0; fi
for n in ${[window, ...otherNames].map(_sq).join(' ')}; do
  for w in \$(tmux list-windows -a -F '#{window_id} #{session_name}|||#{window_name}' 2>/dev/null |
      awk -v a="\$S|||\$n" -v b="\$n|||" '{i=\$1; sub(/^[^ ]* /,"")} \$0==a || index(\$0,b)==1 {print i}'); do
    case \$(tmux display-message -p -t "\$w" '#{pane_current_command}') in
      bash|sh|zsh)
        if tmux capture-pane -p -t "\$w" | grep -v '^ *\$' | tail -n 1 | grep -q 'press Enter to close\\]'; then
          tmux kill-window -t "\$w"; continue
        fi;;
    esac
    tmux display-message -p -t "\$w" '@@EXISTS #{window_id} #{window_index}'; exit 0
  done
done
if tmux has-session -t "=\$S" 2>/dev/null; then
  W=\$(tmux new-window -d -P -F '#{window_id} #{window_index}' -t "=\$S:" -n "\$N" -c ${_sq(path)} ${_sq(shell)})
else
  W=\$(tmux new-session -d -P -F '#{window_id} #{window_index}' -s "\$S" -n "\$N" -x 200 -y 50 -c ${_sq(path)} ${_sq(shell)})
fi
[ -n "\$W" ] || exit 1
tmux set-window-option -t "\${W%% *}" automatic-rename off >/dev/null 2>&1
tmux set-window-option -t "\${W%% *}" allow-rename off >/dev/null 2>&1
echo "@@OK \$W"
)''');
  final m = RegExp(r'@@(OK|EXISTS) (@\d+) (\d+)').firstMatch(out);
  if (m == null) {
    final reason = RegExp(r'@@ERR (.*)').firstMatch(out)?.group(1) ?? out.trim();
    throw Exception(reason.isEmpty ? 'tmux did not start' : reason);
  }
  return (id: m[2]!, index: int.parse(m[3]!), existed: m[1] == 'EXISTS');
}

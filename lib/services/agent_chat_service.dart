import 'dart:convert';

/// A Claude Code process running on the server.
class LiveAgent {
  final String pid;
  final String sessionId;
  final String cwd;
  final String name;

  /// `idle`, `busy` or `waiting` (a prompt or dialog is open). Empty when this
  /// Claude Code version doesn't report it.
  final String status;
  final String waitingFor;

  /// tmux pane that contains the process, null when it isn't in tmux.
  final String? paneId;
  final String? tmuxSession;
  final int? windowIndex;

  LiveAgent({
    required this.pid,
    required this.sessionId,
    this.cwd = '',
    this.name = '',
    this.status = '',
    this.waitingFor = '',
    this.paneId,
    this.tmuxSession,
    this.windowIndex,
  });
}

class TranscriptChunk {
  /// Byte range of the session file this covers. [start] differs from the
  /// requested offset when the file was replaced by a shorter one.
  final int start;
  final int end;
  final String lines;
  TranscriptChunk(this.start, this.end, this.lines);
}

class AgentUpdate {
  /// Null when the process is gone.
  final LiveAgent? agent;

  /// Null when the session file doesn't exist (yet).
  final TranscriptChunk? chunk;
  AgentUpdate(this.agent, this.chunk);
}

/// Reads and drives Claude Code sessions with plain shell commands.
/// Scripts must run on Linux and macOS (bash 3.2, BSD tools).
class AgentChatService {
  /// Runs a bash script on the server and returns its stdout.
  final Future<String> Function(String script) run;
  AgentChatService(this.run);

  static String _sq(String s) => "'${s.replaceAll("'", "'\\''")}'";

  static const _functions = r'''
field() { printf '%s' "$J" | grep -oE "\"$1\":\"[^\"]*\"" | head -n1 | cut -d'"' -f4; }
# Loads ~/.claude/sessions/<pid>.json into J. Fails when that process is gone,
# including when the pid now belongs to another program (start time differs).
load() {
  J=$(tr -d '\n' < "$HOME/.claude/sessions/$1.json" 2>/dev/null)
  [ -n "$J" ] && kill -0 "$1" 2>/dev/null || return 1
  s0=$(field procStart | tr -s ' ')
  [ -n "$s0" ] || return 0
  if [ -r "/proc/$1/stat" ]; then s1=$(sed 's/.*) //' "/proc/$1/stat" | cut -d' ' -f20)
  else s1=$(TZ=UTC LC_ALL=C ps -o lstart= -p "$1" | tr -s ' ' | sed 's/ *$//'); fi
  [ "$s0" = "$s1" ]
}
# Prints the tmux pane whose shell is an ancestor of the process.
pane_of() {
  a=$(ps -axo pid=,ppid= | awk -v p="$1" '{pp[$1]=$2} END{while(p>1&&n++<40){printf " %s",p;p=pp[p]}print " "}')
  tmux list-panes -a -F '#{pane_pid}|||#{pane_id}|||#{window_index}|||#{session_name}' 2>/dev/null |
    while IFS= read -r l; do case "$a" in *" ${l%%|||*} "*) printf '%s\n' "${l#*|||}"; break;; esac; done
}
emit() { printf '@@R\t%s\t%s\n' "$(pane_of "$1")" "$J"; }
''';

  Future<List<LiveAgent>> listLive() async {
    final out = await run('''($_functions
for f in "\$HOME"/.claude/sessions/*.json; do
  p=\${f##*/}; p=\${p%.json}
  load "\$p" && emit "\$p"
done
)''');
    return const LineSplitter().convert(out).map(parseAgent).whereType<LiveAgent>().toList();
  }

  static LiveAgent? parseAgent(String line) {
    if (!line.startsWith('@@R\t')) return null;
    final f = line.split('\t');
    if (f.length < 3) return null;
    try {
      final j = jsonDecode(f.sublist(2).join('\t')) as Map<String, dynamic>;
      final pane = f[1].split('|||');
      final inTmux = pane.length >= 3;
      return LiveAgent(
        pid: '${j['pid']}',
        sessionId: j['sessionId'] as String,
        cwd: j['cwd'] as String? ?? '',
        name: j['name'] as String? ?? '',
        status: j['status'] as String? ?? '',
        waitingFor: j['waitingFor'] as String? ?? '',
        paneId: inTmux ? pane[0] : null,
        windowIndex: inTmux ? int.tryParse(pane[1]) : null,
        tmuxSession: inTmux ? pane.sublist(2).join('|||') : null,
      );
    } catch (_) {
      return null;
    }
  }

  /// State of process [pid] (if given) plus what was appended to the session
  /// file after byte [offset]. With no [offset], the last [tailBytes].
  Future<AgentUpdate> poll(String sessionId, {String? pid, int? offset, int tailBytes = 0}) async {
    // Only whole lines are returned. Records the chat doesn't show are dropped
    // here, as are inline images and signatures, to keep mobile traffic low.
    final out = await run('''($_functions
${pid == null ? '' : 'load ${_sq(pid)} && emit ${_sq(pid)}'}
F=\$(ls "\$HOME"/.claude/projects/*/${_sq(sessionId)}.jsonl 2>/dev/null | head -n1)
[ -n "\$F" ] || exit 0
S=\$(( \$(wc -c < "\$F") ))
O=${offset ?? '\$((S-$tailBytes))'}
[ "\$O" -ge 0 ] && [ "\$O" -le "\$S" ] || O=0
range() { tail -c +\$((O+1)) "\$F" | head -c \$((S-O)); }
if [ "\$S" -gt "\$O" ] && [ "\$(range | tail -c 1 | wc -l)" -eq 0 ]; then
  S=\$((S - \$(range | tail -n 1 | wc -c)))
fi
printf '@@O\\t%s\\t%s\\n' "\$O" "\$S"
[ "\$S" -gt "\$O" ] || exit 0
range | LC_ALL=C grep -E '"type":"(user|assistant|queued_command)"|"subtype":"compact_boundary"' |
  LC_ALL=C sed -E 's/"(data|base64|signature)":"[A-Za-z0-9+\\/=]*"/"\\1":""/g'
)''');
    LiveAgent? agent;
    var rest = out;
    if (rest.startsWith('@@R\t')) {
      final nl = rest.indexOf('\n');
      agent = parseAgent(rest.substring(0, nl));
      rest = rest.substring(nl + 1);
    }
    TranscriptChunk? chunk;
    if (rest.startsWith('@@O\t')) {
      final nl = rest.indexOf('\n');
      final f = rest.substring(0, nl).split('\t');
      chunk = TranscriptChunk(int.parse(f[1]), int.parse(f[2]), rest.substring(nl + 1));
    }
    return AgentUpdate(agent, chunk);
  }

  /// Re-checks everything on the server right before typing: the pane must
  /// still hold this very process and session.
  static String _target(LiveAgent a) => '''
load ${_sq(a.pid)} || { echo "@@ERR Claude is no longer running"; exit 0; }
[ "\$(field sessionId)" = ${_sq(a.sessionId)} ] || { echo "@@ERR This Claude switched to another session"; exit 0; }
P=\$(pane_of ${_sq(a.pid)}); P=\${P%%|||*}
[ -n "\$P" ] || { echo "@@ERR Not running inside tmux"; exit 0; }
status() { load ${_sq(a.pid)}; field status; }
''';

  /// Types [text] into Claude's prompt and submits it. Returns null on
  /// success, else why it wasn't sent. Never types into an open dialog: Enter
  /// there would accept the highlighted answer (e.g. approve a command).
  Future<String?> send(LiveAgent a, String text) async {
    // Slash commands are typed, everything else is one bracketed paste so
    // newlines don't submit early.
    final type = text.startsWith('/') && !text.contains('\n')
        ? 'tmux send-keys -t "\$P" -l -- ${_sq(text)}'
        : 'printf %s ${_sq(text)} | tmux load-buffer -b tc-chat - && tmux paste-buffer -p -d -b tc-chat -t "\$P"';
    final out = await run('''($_functions${_target(a)}
case "\$(status)" in idle|busy) ;;
  waiting) echo "@@ERR Claude is waiting for an answer. Open it in tmux first"; exit 0;;
  *) echo "@@ERR Can't tell if Claude is ready (older Claude Code?). Open it in tmux"; exit 0;; esac
[ "\$(tmux display-message -p -t "\$P" '#{pane_in_mode}')" = 0 ] || tmux send-keys -t "\$P" -X cancel
$type || { echo "@@ERR tmux refused the text"; exit 0; }
sleep 0.4
if [ "\$(status)" = waiting ]; then echo "@@ERR A prompt opened meanwhile. Text not submitted"; exit 0; fi
tmux send-keys -t "\$P" Enter && echo @@OK
)''');
    return _result(out);
  }

  /// Interrupts the current turn. Claude may put the interrupted prompt back
  /// into its input box, where the next message would be appended to it, so
  /// the box is cleared afterwards. A message queued before the interrupt may
  /// start right away instead; Claude is then busy again, as in the terminal.
  Future<String?> stop(LiveAgent a) async {
    final out = await run('''($_functions${_target(a)}
[ "\$(status)" = busy ] || { echo "@@ERR Claude is not working right now"; exit 0; }
[ "\$(tmux display-message -p -t "\$P" '#{pane_in_mode}')" = 0 ] || tmux send-keys -t "\$P" -X cancel
tmux send-keys -t "\$P" Escape
i=0; while [ \$i -lt 10 ] && [ "\$(status)" = busy ]; do sleep 0.2; i=\$((i+1)); done
sleep 0.3
if [ "\$(status)" = idle ]; then tmux send-keys -t "\$P" -N 60 C-u; fi
echo @@OK
)''');
    return _result(out);
  }

  static String? _result(String out) {
    if (out.contains('@@OK')) return null;
    final m = RegExp(r'@@ERR (.*)').firstMatch(out);
    return m?.group(1) ?? 'No reply from the server';
  }
}

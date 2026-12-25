import 'dart:convert';
import 'codex_script.dart';
import '../models/agent_prompt.dart';

/// A Claude Code, Codex or Antigravity (agy) process running on the server.
class LiveAgent {
  /// `claude` or `agy`.
  final String provider;
  final String pid;
  final String sessionId;
  final String cwd;
  final String name;

  /// `idle`, `busy` or `waiting` (a prompt or dialog is open). Empty when the
  /// agent doesn't report it.
  final String status;
  final String waitingFor;

  /// tmux pane that contains the process, null when it isn't in tmux.
  final String? paneId;
  final String? tmuxSession;
  final int? windowIndex;

  bool get isAgy => provider == 'agy';

  LiveAgent({
    this.provider = 'claude',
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

  /// The open dialog while the agent is `waiting`, null if it can't be
  /// answered with a number.
  final AgentPrompt? prompt;
  AgentUpdate(this.agent, this.chunk, [this.prompt]);
}

/// Reads and drives agent sessions with plain shell commands. Scripts must run
/// on Linux and macOS (bash 3.2, BSD tools); Codex and Antigravity also need python3.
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
# Prints the screen below the last full-width rule: an open dialog. -u, or
# tmux may replace the box characters when the SSH session has no UTF-8 locale.
dialog() {
  r=$(printf "%$(tmux display-message -p -t "$1" '#{pane_width}')s" '' | sed 's/ /─/g')
  tmux -u capture-pane -p -t "$1" |
    awk -v r="$r" '$0==r {n=0; on=1; next} on {b[n++]=$0} END {for(i=0;i<n;i++) print b[i]}'
}
emit_dialog() {
  P=$(pane_of "$1"); P=${P%%|||*}
  [ -z "$P" ] || dialog "$P" | awk '{print "@@D\t" $0}'
}
agy() {
  command -v python3 >/dev/null 2>&1 && [ -d "$HOME/.gemini/antigravity-cli" ] || return 0
  python3 - "$@" <<'PYEOF'
import glob, json, os, sqlite3, subprocess, sys
root = os.path.expanduser("~/.gemini/antigravity-cli")

def query(path, sql, *args):
    modes = ["mode=ro"]
    # agy closes a conversation's DB while it waits. Opening a closed WAL
    # database with mode=ro fails in some sqlite builds and leaves files behind
    # in others; without a -wal file nothing is pending, so read it immutable.
    if os.path.isfile(path) and not os.path.exists(path + "-wal"):
        modes.insert(0, "immutable=1")
    for m in modes:
        try:
            c = sqlite3.connect("file:%s?%s" % (path, m), uri=True, timeout=2)
            try:
                return c.execute(sql, args).fetchall()
            finally:
                c.close()
        except Exception:
            pass
    return []

# Each agy keeps presence/<conversation>.lock open for what it has loaded.
def locks():
    out = []
    if os.path.isdir("/proc/self/fd"):
        for fd in glob.glob("/proc/[0-9]*/fd/*"):
            try:
                out.append((fd.split("/")[2], os.readlink(fd)))
            except OSError:
                pass
    else:
        pid, r = "", subprocess.run(["lsof", "-Fpn", "-c", "agy"], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
        for l in r.stdout.decode("utf-8", "replace").splitlines():
            if l[:1] == "p": pid = l[1:]
            elif l[:1] == "n": out.append((pid, l[1:]))
    return sorted({(p, os.path.basename(f)[:-5]) for p, f in out
                   if f.endswith(".lock") and "/antigravity-cli/presence/" in f})

def info(cid):
    rows = query(root + "/conversation_summaries.db",
        "SELECT title, status, workspace_uris FROM conversation_summaries WHERE conversation_id = ?", cid)
    title, st, uris = rows[0] if rows else ("", "", "[]")
    st = st.replace("CASCADE_RUN_STATUS_", "")
    st = "idle" if st == "IDLE" else "busy" if st in ("RUNNING", "BUSY", "CANCELING") else ""
    conv = root + "/conversations/" + cid + ".db"
    if not st:
        # The column is blanked for every row when another agy starts. Idle
        # when the last step is a finished reply (type 15, status 3) or was
        # cancelled / failed (6, 7).
        last = query(conv, "SELECT step_type, status FROM steps ORDER BY idx DESC LIMIT 1")
        if last:
            st = "idle" if last[0] == (15, 3) or last[0][1] in (6, 7) else "busy"
    # Step status 9 = waiting for the user (permission prompt).
    if query(conv, "SELECT 1 FROM steps WHERE status = 9 LIMIT 1"):
        st = "waiting"
    try:
        cwd = json.loads(uris)[0].replace("file://", "", 1)
    except Exception:
        cwd = ""
    return {"provider": "agy", "sessionId": cid, "name": title, "status": st, "cwd": cwd,
            "waitingFor": "permission prompt" if st == "waiting" else ""}

def put(s):
    sys.stdout.buffer.write((s + "\n").encode("utf-8", "replace"))

# True when the input box is on screen: a ">" line between two full-width
# rules at the bottom, with only a status line or two below. Permission prompts
# replace it, pickers open a panel below it. History separators are narrower rules.
def box(pane):
    def tmux(*a):
        return subprocess.run(("tmux", "-u") + a, stdout=subprocess.PIPE).stdout.decode("utf-8", "replace")
    width = int(tmux("display-message", "-p", "-t", pane, "#{pane_width}"))
    lines = [l.rstrip() for l in tmux("capture-pane", "-p", "-t", pane).splitlines() if l.strip()]
    rules = [i for i, l in enumerate(lines) if l == "\u2500" * width]
    return (len(rules) >= 2 and len(lines) - 1 - rules[-1] <= 3
            and lines[rules[-2] + 1].startswith(">"))

mode = sys.argv[1]
if mode == "box":
    put("yes" if box(sys.argv[2]) else "no")
elif mode == "status":
    put(info(sys.argv[2])["status"])
elif mode == "list":
    held = locks()
    for pid, cid in held:
        if len(sys.argv) > 2 and sys.argv[2] != pid:
            continue
        d = info(cid)
        d["pid"] = pid
        # Which one is on screen is unknown when several are loaded.
        if sum(p == pid for p, _ in held) > 1:
            d["status"] = ""
        put(pid + "\t" + json.dumps(d))
elif mode == "read":
    cid, offset, tail = sys.argv[2], sys.argv[3], int(sys.argv[4])
    path = os.path.join(root, "brain", cid, ".system_generated", "logs", "transcript_full.jsonl")
    if os.path.isfile(path):
        size = os.path.getsize(path)
        start = int(offset) if offset else size - tail
        if start < 0 or start > size:
            start = 0
        with open(path, "rb") as f:
            f.seek(start)
            data = f.read(size - start)
        data = data[:data.rfind(b"\n") + 1]
        put("@@O\t%d\t%d" % (start, start + len(data)))
        for line in data.split(b"\n"):
            try:
                d = json.loads(line.decode("utf-8"))
            except ValueError:
                continue
            if d.get("type") not in ("USER_INPUT", "PLANNER_RESPONSE", "GENERIC", "CHECKPOINT"):
                continue
            d.pop("thinking", None)
            if d["type"] == "CHECKPOINT":
                d["content"] = ""
            c = d.get("content")
            if d["type"] == "GENERIC" and c and len(c) > 20000:
                d["content"] = c[:20000] + "\n[cut, %d more characters]" % (len(c) - 20000)
            put(json.dumps(d, ensure_ascii=False))
PYEOF
}
emit_agy() {
  agy list $1 | while IFS=$(printf '\t') read -r p J; do
    emit "$p"
    case "$2$J" in dialog*'"status": "waiting"'*) emit_dialog "$p";; esac
  done
}
''';

  Future<List<LiveAgent>> listLive() async {
    final out = await run('''($_functions
for f in "\$HOME"/.claude/sessions/*.json; do
  p=\${f##*/}; p=\${p%.json}
  load "\$p" && emit "\$p"
done
emit_agy
$codexScript
codex_sessions list
)''');
    return const LineSplitter().convert(out).map(parseAgent).whereType<LiveAgent>().toList();
  }

  /// Folder a Claude session was started in, which `--resume` needs. Null when
  /// unknown or gone.
  Future<String?> claudeFolder(String sessionId) async {
    final out = await run('''(
F=\$(ls "\$HOME"/.claude/projects/*/${_sq(sessionId)}.jsonl 2>/dev/null | head -n1)
[ -n "\$F" ] || exit 0
D=\$(grep -m1 -oE '"cwd":"[^"]*"' "\$F" | head -n1 | cut -d'"' -f4)
[ -d "\$D" ] && printf '%s' "\$D"
)''');
    return out.isEmpty ? null : out;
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
        provider: j['provider'] as String? ?? 'claude',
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
  Future<AgentUpdate> poll(String sessionId,
      {String provider = 'claude', String? pid, int? offset, int tailBytes = 0}) async {
    if (provider == 'codex') {
      final out = await run('''($codexScript
codex_sessions read ${_sq(sessionId)} "${offset ?? ''}" $tailBytes ${_sq(pid ?? '')}
)''');
      return _parseUpdate(out, sessionId);
    }
    if (provider == 'agy') {
      final out = await run('''($_functions
${pid == null ? '' : 'emit_agy ${_sq(pid)} dialog'}
agy read ${_sq(sessionId)} "${offset ?? ''}" $tailBytes
)''');
      return _parseUpdate(out, sessionId);
    }
    // Only whole lines are returned. Records the chat doesn't show are dropped
    // here, as are inline images and signatures, to keep mobile traffic low.
    final out = await run('''($_functions
${pid == null ? '' : 'load ${_sq(pid)} && emit ${_sq(pid)} && [ "\$(field status)" = waiting ] && emit_dialog ${_sq(pid)}'}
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
    return _parseUpdate(out, sessionId);
  }

  static AgentUpdate _parseUpdate(String out, String sessionId) {
    LiveAgent? agent;
    var rest = out;
    while (rest.startsWith('@@R\t')) {
      final nl = rest.indexOf('\n');
      final a = parseAgent(rest.substring(0, nl));
      // An agy process can have several conversations loaded.
      if (agent == null || a?.sessionId == sessionId) agent = a;
      rest = rest.substring(nl + 1);
    }
    final screen = <String>[];
    while (rest.startsWith('@@D\t')) {
      final nl = rest.indexOf('\n');
      screen.add(rest.substring(4, nl));
      rest = rest.substring(nl + 1);
    }
    TranscriptChunk? chunk;
    if (rest.startsWith('@@O\t')) {
      final nl = rest.indexOf('\n');
      final f = rest.substring(0, nl).split('\t');
      chunk = TranscriptChunk(int.parse(f[1]), int.parse(f[2]), rest.substring(nl + 1));
    }
    return AgentUpdate(agent, chunk, AgentPrompt.parse(screen));
  }

  /// Re-checks everything on the server right before typing: the pane must
  /// still hold this very process and session.
  static String _target(LiveAgent a) => switch (a.provider) {
    'codex' => '''$codexScript
P=${_sq(a.paneId ?? '')}
status() { codex_sessions status ${_sq(a.sessionId)} ${_sq(a.pid)} "\$P"; }
ready() { case "\$(status)" in idle|busy) return 0;; *) return 1;; esac; }
''',
    'agy' => _agyTarget(a),
    _ => _claudeTarget(a),
  };

  static String _agyTarget(LiveAgent a) => '''
[ "\$(agy list ${_sq(a.pid)} | wc -l)" -le 1 ] || { echo "@@ERR This agy has several conversations loaded. Open it in tmux"; exit 0; }
agy list ${_sq(a.pid)} | grep -qF ${_sq('"sessionId": "${a.sessionId}"')} || { echo "@@ERR This agy is gone or switched to another conversation"; exit 0; }
P=\$(pane_of ${_sq(a.pid)}); P=\${P%%|||*}
[ -n "\$P" ] || { echo "@@ERR Not running inside tmux"; exit 0; }
status() { agy status ${_sq(a.sessionId)}; }
ready() { [ "\$(agy box "\$P")" = yes ]; }
''';

  static String _claudeTarget(LiveAgent a) => '''
load ${_sq(a.pid)} || { echo "@@ERR Claude is no longer running"; exit 0; }
[ "\$(field sessionId)" = ${_sq(a.sessionId)} ] || { echo "@@ERR This Claude switched to another session"; exit 0; }
P=\$(pane_of ${_sq(a.pid)}); P=\${P%%|||*}
[ -n "\$P" ] || { echo "@@ERR Not running inside tmux"; exit 0; }
status() { load ${_sq(a.pid)}; field status; }
ready() { :; }
''';

  /// Types [text] into the agent's prompt and submits it. Returns null on
  /// success, else why it wasn't sent. Never types into an open dialog: Enter
  /// there would accept the highlighted answer (e.g. approve a command).
  Future<String?> send(LiveAgent a, String text) async {
    // Slash commands are typed, everything else is one bracketed paste so
    // newlines don't submit early.
    final slash = text.startsWith('/') && !text.contains('\n');
    final type = slash
        ? 'tmux send-keys -t "\$P" -l -- ${_sq(text)}'
        : 'printf %s ${_sq(text)} | tmux load-buffer -b tc-chat - && tmux paste-buffer -p -d -b tc-chat -t "\$P"';
    final out = await run('''($_functions${_target(a)}
case "\$(status)" in idle|busy) ;;
  waiting) echo "@@ERR The agent is waiting for an answer. Open it in tmux first"; exit 0;;
  *) echo "@@ERR Can't tell if the agent is ready (older version?). Open it in tmux"; exit 0;; esac
[ "\$(tmux display-message -p -t "\$P" '#{pane_in_mode}')" = 0 ] || tmux send-keys -t "\$P" -X cancel
ready || { echo "@@ERR A menu or prompt is open. Open it in tmux first"; exit 0; }
$type || { echo "@@ERR tmux refused the text"; exit 0; }
sleep 0.4
if [ "\$(status)" = waiting ]${slash && a.provider != 'codex' ? '' : ' || ! ready'}; then echo "@@ERR A prompt opened meanwhile. Text not submitted"; exit 0; fi
tmux send-keys -t "\$P" Enter && echo @@OK
)''');
    return _result(out);
  }

  /// Picks option [number] of [prompt]. The key acts at once, so it is only
  /// pressed while the screen still shows exactly that dialog.
  Future<String?> answer(LiveAgent a, AgentPrompt prompt, int number) async {
    final out = await run('''($_functions${_target(a)}
[ "\$(status)" = waiting ] || { echo "@@ERR It was already answered"; exit 0; }
[ "\$(tmux display-message -p -t "\$P" '#{pane_in_mode}')" = 0 ] || tmux send-keys -t "\$P" -X cancel
[ "\$(dialog "\$P" | head -n ${prompt.block.length})" = ${_sq(prompt.block.join('\n'))} ] || { echo "@@ERR The prompt changed. Check it again"; exit 0; }
tmux send-keys -t "\$P" -l $number && echo @@OK
)''');
    return _result(out);
  }

  /// Interrupts the current turn. The agent may put the interrupted prompt back
  /// into its input box, where the next message would be appended to it, so
  /// the box is cleared afterwards. A message queued before the interrupt may
  /// start right away instead; the agent is then busy again, as in the terminal.
  Future<String?> stop(LiveAgent a) async {
    final out = await run('''($_functions${_target(a)}
[ "\$(status)" = busy ] || { echo "@@ERR Nothing is running right now"; exit 0; }
[ "\$(tmux display-message -p -t "\$P" '#{pane_in_mode}')" = 0 ] || tmux send-keys -t "\$P" -X cancel
tmux send-keys -t "\$P" Escape
i=0; while [ \$i -lt 10 ] && [ "\$(status)" = busy ]; do sleep 0.2; i=\$((i+1)); done
sleep 0.3
if [ "\$(status)" = idle ] && ready; then tmux send-keys -t "\$P" -N 60 C-u; fi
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

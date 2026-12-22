/// Shared by the AGENT history scan and CHAT polling over SSH.
const codexScript = r'''
codex_sessions() {
  command -v python3 >/dev/null && [ -d "${CODEX_HOME:-$HOME/.codex}/sessions" ] || return 0
  python3 - "$@" <<'CODEXPY' 2>/dev/null
import json, os, re, sqlite3, subprocess, sys
from pathlib import Path

root = Path(os.environ.get("CODEX_HOME") or Path.home()/".codex").resolve()
sessions = root/"sessions"
mode, *args = sys.argv[1:]
uuid = re.compile(r"[a-fA-F0-9]{8}(?:-[a-fA-F0-9]{4}){3}-[a-fA-F0-9]{12}")
db = None
for file in sorted(root.glob("state_*.sqlite"), reverse=True):
    try:
        db = sqlite3.connect(file.as_uri()+"?mode=ro", uri=True, timeout=0.1)
        db.row_factory = sqlite3.Row
        db.execute("select id from threads limit 1")
        break
    except sqlite3.Error:
        db = None

def records(f):
    for line in f:
        try:
            row = json.loads(line)
            if isinstance(row, dict) and isinstance(row.get("payload"), dict):
                yield row["type"], row["payload"]
        except (ValueError, KeyError):
            pass

def metadata(path):
    try:
        with path.open("rb") as f:
            kind, meta = next(records(f))
            if kind == "session_meta" and uuid.fullmatch(meta.get("id", "")):
                return meta
    except (OSError, StopIteration):
        pass
    return {}

def title(sid):
    if db:
        try:
            row = db.execute("select * from threads where id=?", (sid,)).fetchone()
            if row:
                d = dict(row)
                return d.get("name") or d.get("title") or ""
        except sqlite3.Error:
            pass
    return ""

def history(cwd, limit):
    found = []
    for path in sessions.glob("*/*/*/rollout-*.jsonl"):
        meta = metadata(path)
        if not meta or os.path.realpath(meta.get("cwd","")) != cwd or isinstance(meta.get("source"), dict):
            continue
        try:
            stat = path.stat()
        except OSError:
            continue
        found.append((stat.st_mtime, path, stat.st_size, meta["id"]))
    print("@@N\tcodex\t%d" % len(found))
    for mtime, path, size, sid in sorted(found, reverse=True)[:limit]:
        with path.open("rb") as f:
            prompts = [t[:300] for k,p in records(f) if k == "response_item" and p.get("role") == "user"
                       for t in [message(p)] if t]
        print("@@S\t%s\t%d\t%d\t%d\tcodex" % (sid, mtime, size, len(prompts)))
        name = title(sid) or (prompts[0] if prompts else "")
        if name:
            print('@@T\t"customTitle":' + json.dumps(name[:300]))
        if prompts:
            print('@@L\t"lastPrompt":' + json.dumps(prompts[-1]))

def message(p):
    text = "\n".join(c.get("text","") for c in p.get("content",[]) if c.get("type") in ("input_text","output_text")).strip()
    return "" if text.startswith(("<environment_context>", "# AGENTS.md instructions", "<turn_aborted>", "<subagent_notification>")) else text

def read(sid, offset, tail):
    if not uuid.fullmatch(sid):
        return
    path = None
    if db:
        try:
            row = db.execute("select rollout_path from threads where id=?", (sid,)).fetchone()
            if row:
                candidate = Path(row[0]).resolve()
                if sessions in candidate.parents and candidate.name.endswith("-"+sid+".jsonl") and candidate.is_file():
                    path = candidate
        except sqlite3.Error:
            pass
    if not path:
        path = next(sessions.glob("*/*/*/rollout-*-"+sid+".jsonl"), None)
    if not path:
        return
    with path.open("rb") as f:
        size = f.seek(0, 2)
        start = int(offset) if offset else size-int(tail)
        if not 0 <= start <= size:
            start = 0
        f.seek(start)
        data = f.read(size-start)
    data = data[:data.rfind(b"\n")+1]
    print("@@O\t%d\t%d" % (start, start+len(data)))
    for kind,p in records(data.splitlines()):
        typ = p.get("type")
        if kind == "response_item" and typ == "message" and p.get("role") in ("user","assistant"):
            text = message(p)
            if text:
                print(json.dumps({"type":"codex_message","role":p["role"],"text":text}))
        elif kind == "response_item" and typ in ("function_call","custom_tool_call","function_call_output","custom_tool_call_output"):
            if typ.endswith("_output"):
                p["output"] = str(p.get("output",""))[:20000]
            print(json.dumps({"type":"codex_tool","payload":p}))
        elif kind == "event_msg" and typ == "turn_aborted":
            print('{"type":"codex_interrupted"}')
        elif kind == "compacted":
            print('{"type":"system","subtype":"compact_boundary"}')

def run(*cmd):
    try:
        return subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL).stdout.decode("utf8","replace").splitlines()
    except OSError:
        return []

def opened():
    if Path("/proc/self/fd").exists():
        for proc in Path("/proc").glob("[0-9]*"):
            try:
                if proc.stat().st_uid != os.getuid() or proc.joinpath("comm").read_text().strip() != "codex":
                    continue
                for fd in proc.joinpath("fd").iterdir():
                    try:
                        yield proc.name, os.readlink(fd)
                    except OSError:
                        pass
            except OSError:
                pass
    else:
        for line in run("lsof","-nP","-Fpcn","-c","codex"):
            if line.startswith("p"):
                pid = line[1:]
            elif line.startswith("n"):
                yield pid, line[1:]

def live():
    parents = dict(line.split() for line in run("ps","-axo","pid=,ppid=") if len(line.split()) == 2)
    panes = []
    for line in run("tmux","-u","list-panes","-a","-F","#{pane_pid}\t#{pane_id}\t#{window_index}\t#{session_name}\t#{pane_current_command}\t#{pane_current_path}\t#{pane_title}"):
        fields = line.split("\t")
        if len(fields) == 7 and fields[4] == "codex":
            panes.append(fields)
    agents = []
    for pid, file in set(opened()):
        if not file.startswith(str(sessions)+"/") or not file.endswith(".jsonl"):
            continue
        path = Path(file)
        meta = metadata(path)
        if not meta or isinstance(meta.get("source"),dict):
            continue
        sid, cwd = meta["id"], meta.get("cwd","")
        if mode == "history" and os.path.realpath(cwd) != os.path.realpath(args[0]):
            continue
        name = title(sid)
        ancestors = set()
        parent = pid
        while parent in parents and parent not in ancestors:
            ancestors.add(parent)
            parent = parents[parent]
        matches = [p for p in panes if p[0] in ancestors]
        # Shared app-server owns the rollout. Require an exact named TUI in this directory.
        if not matches and name:
            matches = [p for p in panes if p[5] == cwd and re.sub(r"^[\u2800-\u28ff] ", "", p[6]) == name+" | "+Path(cwd).name]
        pane = matches[0] if len(matches) == 1 else None
        status = "idle"
        with path.open("rb") as f:
            f.seek(max(0, path.stat().st_size-131072))
            for k,p in records(f):
                if k == "event_msg":
                    if p.get("type") == "task_started":
                        status = "busy"
                    elif p.get("type") in ("task_complete","turn_aborted"):
                        status = "idle"
        agents.append((pane, dict(provider="codex",pid=pid,sessionId=sid,cwd=cwd,name=name[:120],status=status)))
    for pane,a in agents:
        if pane and sum(p == pane for p,_ in agents) > 1:
            pane = None
        if pane:
            # A permission picker also uses ›. Require a visible text cursor
            # inside the composer, including after a multiline paste.
            cursor = run("tmux","display-message","-pt",pane[1],"#{cursor_flag} #{cursor_y}")
            lines = run("tmux","-u","capture-pane","-pt",pane[1])
            y = int(cursor[0][2:]) if cursor and cursor[0].startswith("1 ") else -1
            prompt = next((i for i in range(min(y,len(lines)-1),-1,-1) if lines[i].startswith("›")), -1)
            if prompt < 0 or y < len(lines)-9 or re.match(r"›\s*\d+\.",lines[prompt]):
                a["status"] = "waiting"
            elif any("esc to interrupt" in l.lower() for l in lines):
                a["status"] = "busy"
        yield pane,a

if mode == "history":
    history(os.path.realpath(args[0]),int(args[1]))
if mode != "read" or args[3]:
    for pane,a in live():
        if mode == "history":
            print("@@R",a["sessionId"],a["pid"],pane[1] if pane else "",a["status"],"codex",sep="\t")
        elif mode == "status":
            if pane and [a["sessionId"],a["pid"],pane[1]] == args:
                print(a["status"])
        elif mode == "list" or (a["sessionId"] == args[0] and a["pid"] == args[3]):
            print("@@R","|||".join(pane[1:4]) if pane else "",json.dumps(a),sep="\t")
if mode == "read":
    read(*args[:3])
CODEXPY
}
''';

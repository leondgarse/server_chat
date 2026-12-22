import 'dart:convert';

/// One thing shown in the Chat tab.
sealed class ChatItem {}

class UserMessage extends ChatItem {
  final String text;
  UserMessage(this.text);
}

class AssistantMessage extends ChatItem {
  final String text;
  AssistantMessage(this.text);
}

/// Small grey line: interruptions, slash commands, compaction…
class ChatNote extends ChatItem {
  final String text;
  ChatNote(this.text);
}

class ToolCall extends ChatItem {
  final String name;
  final Map<String, dynamic> input;

  /// Null until the matching result record arrives.
  String? result;
  bool isError = false;
  ToolCall(this.name, this.input);

  bool get isRunning => result == null;

  String _str(String key) => input[key] is String ? input[key] as String : '';

  /// One-line summary for the collapsed card.
  String get summary {
    for (final key in const [
      'toolSummary', 'CommandLine', 'description', 'command', 'cmd', 'file_path', 'notebook_path', 'pattern',
      'query', 'url', 'skill', 'prompt',
    ]) {
      final v = _str(key).replaceAll(RegExp(r'\s+'), ' ').trim();
      if (v.isNotEmpty) return v;
    }
    return '';
  }

  /// What the tool was asked to do, for the expanded card.
  String get detail {
    if (name == 'Bash') return _str('command');
    if (name == 'run_command') return _str('CommandLine');
    if (name == 'Edit') {
      String mark(String key, String sign) =>
          _str(key).split('\n').map((l) => '$sign $l').join('\n');
      return '${_str('file_path')}\n${mark('old_string', '-')}\n${mark('new_string', '+')}';
    }
    if (name == 'Write') return '${_str('file_path')}\n${_str('content')}';
    return const JsonEncoder.withIndent('  ').convert(input);
  }
}

/// Turns a session file into [ChatItem]s: Claude Code's
/// `~/.claude/projects/<enc>/<id>.jsonl` or Antigravity's
/// `brain/<id>/.system_generated/logs/transcript_full.jsonl`. Fed incrementally, so a [ToolCall] is updated in place
/// when its result shows up later.
class AgentTranscript {
  final List<ChatItem> items = [];
  final Map<String, ToolCall> _tools = {};
  final Set<String> _seen = {};

  /// Antigravity results carry no call id, they follow in call order.
  final List<ToolCall> _agyCalls = [];

  /// Parses complete JSONL [lines]; returns the user messages they added.
  List<UserMessage> add(String lines) {
    final before = items.length;
    for (final line in const LineSplitter().convert(lines)) {
      if (line.isEmpty) continue;
      try {
        final j = jsonDecode(line);
        if (j is Map<String, dynamic>) _record(j);
      } catch (_) {
        // First line of a tail starts mid-record; unknown shapes are skipped.
      }
    }
    return items.skip(before).whereType<UserMessage>().toList();
  }

  void _record(Map<String, dynamic> j) {
    if (j.containsKey('step_index')) return _agyRecord(j);
    if (j['isSidechain'] == true || j['isMeta'] == true) return;
    final uuid = j['uuid'];
    if (uuid is String && !_seen.add(uuid)) return;
    switch (j['type']) {
      case 'codex_message':
        final text = j['text'] as String;
        items.add(j['role'] == 'user' ? UserMessage(text) : AssistantMessage(text));
      case 'codex_interrupted':
        items.add(ChatNote('Interrupted'));
      case 'codex_tool':
        _codexTool(j['payload']);
      case 'system':
        if (j['subtype'] == 'compact_boundary') items.add(ChatNote('Conversation compacted'));
      case 'attachment':
        // A message typed while Claude was working, picked up mid-turn.
        final a = j['attachment'];
        if (a is Map && a['type'] == 'queued_command' && a['isMeta'] != true) {
          _userText(_plainText(a['prompt']));
        }
      case 'user':
        if (j['isCompactSummary'] == true) return;
        final content = (j['message'] as Map?)?['content'];
        if (content is String) {
          _userText(content);
        } else if (content is List) {
          for (final b in content.whereType<Map>()) {
            if (b['type'] == 'tool_result') {
              final tool = _tools[b['tool_use_id']];
              tool?.result = _plainText(b['content']);
              tool?.isError = b['is_error'] == true;
            } else if (b['type'] == 'text') {
              _userText(b['text'] as String? ?? '');
            } else if (b['type'] == 'image') {
              items.add(ChatNote('Image attached'));
            }
          }
        }
      case 'assistant':
        final content = (j['message'] as Map?)?['content'];
        if (content is! List) return;
        for (final b in content.whereType<Map>()) {
          if (b['type'] == 'text') {
            final t = (b['text'] as String? ?? '').trim();
            if (t.isNotEmpty) items.add(AssistantMessage(t));
          } else if (b['type'] == 'tool_use') {
            final input = b['input'];
            final call = ToolCall(b['name'] as String? ?? 'tool',
                input is Map ? Map<String, dynamic>.from(input) : const {});
            if (b['id'] is String) _tools[b['id'] as String] = call;
            items.add(call);
          }
        }
    }
  }

  void _codexTool(Map<String, dynamic> payload) {
    final id = payload['call_id'];
    if (id is! String) return;
    if (payload.containsKey('output')) {
      final output = payload['output'] as String;
      final tool = _tools.remove(id);
      tool?.result = output;
      tool?.isError = RegExp(r'(?:Process exited with code |Exit code: )[1-9]').hasMatch(output);
      return;
    }
    final args = _decodeArg(payload['arguments'] ?? payload['input']);
    final call = ToolCall(payload['name'] ?? 'tool',
        args is Map<String, dynamic> ? args : {'input': args});
    _tools[id] = call;
    items.add(call);
  }

  void _agyRecord(Map<String, dynamic> j) {
    final content = (j['content'] as String? ?? '').trim();
    final status = j['status'];
    switch (j['type']) {
      case 'USER_INPUT':
        _userText(_tag(content, 'USER_REQUEST') ?? content);
      case 'CHECKPOINT':
        items.add(ChatNote('Conversation compacted'));
      case 'PLANNER_RESPONSE':
        if (content.isNotEmpty) items.add(AssistantMessage(content));
        if (status == 'CANCELED') items.add(ChatNote('Interrupted'));
        final calls = j['tool_calls'];
        if (calls is! List) return;
        _agyCalls.clear();
        for (final c in calls.whereType<Map>()) {
          final args = c['args'];
          final call = ToolCall(c['name'] as String? ?? 'tool', {
            if (args is Map)
              for (final e in args.entries) '${e.key}': _decodeArg(e.value),
          });
          _agyCalls.add(call);
          items.add(call);
        }
      case 'GENERIC':
        if (_agyCalls.isEmpty) return;
        final exitCode = j['exit_code'];
        _agyCalls.removeAt(0)
          ..result = content.replaceFirst(
              RegExp(r'^(?:(?:Created|Completed) At: .*(?:\n|$))+'), '').trim()
          ..isError = status == 'ERROR' || status == 'CANCELED' || (exitCode is int && exitCode != 0);
    }
  }

  /// Argument values are themselves JSON-encoded (`"\"ls\""`).
  static Object? _decodeArg(Object? v) {
    if (v is! String) return v;
    try {
      return jsonDecode(v);
    } catch (_) {
      return v;
    }
  }

  static String _plainText(Object? content) {
    if (content is String) return content;
    if (content is! List) return '';
    return content.whereType<Map>().map((b) {
      if (b['type'] == 'text') return b['text'] as String? ?? '';
      return b['type'] == 'image' ? '[image]' : '';
    }).where((s) => s.isNotEmpty).join('\n');
  }

  static String? _tag(String text, String tag) =>
      RegExp('<$tag>(.*?)</$tag>', dotAll: true).firstMatch(text)?.group(1)?.trim();

  /// Records with role `user` also carry slash commands, their output and
  /// harness messages, all wrapped in tags.
  void _userText(String raw) {
    final text = raw
        .replaceAll(RegExp(r'<system-reminder>.*?</system-reminder>', dotAll: true), '')
        .trim();
    if (text.isEmpty) return;
    if (text.startsWith('[Request interrupted')) {
      items.add(ChatNote('Interrupted'));
      return;
    }
    final command = _tag(text, 'command-name');
    if (command != null) {
      items.add(ChatNote('$command ${_tag(text, 'command-args') ?? ''}'.trim()));
      return;
    }
    final output = _tag(text, 'local-command-stdout') ?? _tag(text, 'bash-stdout');
    if (output != null) {
      final clean = output.replaceAll(RegExp(r'\x1B\[[0-9;]*m'), '');
      if (clean.isNotEmpty) items.add(ChatNote(clean));
      return;
    }
    final bash = _tag(text, 'bash-input');
    if (bash != null) {
      items.add(ChatNote('! $bash'));
      return;
    }
    if (text.startsWith('<task-notification>')) {
      items.add(ChatNote(_tag(text, 'summary') ?? 'Background task update'));
      return;
    }
    if (text.startsWith('<cross-session-message')) {
      items.add(ChatNote('Message from another session'));
      return;
    }
    if (text.startsWith('<local-command-caveat>')) return;
    items.add(UserMessage(text));
  }
}

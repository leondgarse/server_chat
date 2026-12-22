import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:server_chat/models/agent_transcript.dart';

String rec(String type, Object content, {Map<String, dynamic> extra = const {}}) =>
    '${jsonEncode({'type': type, 'message': {'role': type, 'content': content}, ...extra})}\n';

void main() {
  test('tool result arriving in a later chunk completes its card', () {
    final t = AgentTranscript();
    t.add(rec('assistant', [{'type': 'tool_use', 'id': 'a', 'name': 'Bash', 'input': {'command': 'ls'}}]));
    final call = t.items.single as ToolCall;
    expect(call.isRunning, isTrue);
    t.add(rec('user', [{'type': 'tool_result', 'tool_use_id': 'a', 'content': 'x', 'is_error': true}]));
    expect(t.items, hasLength(1));
    expect(call.result, 'x');
    expect(call.isError, isTrue);
  });

  test('hides meta, sidechain, duplicate and broken records', () {
    final t = AgentTranscript();
    t.add('ncated":1}\n');
    t.add(rec('user', 'meta', extra: {'isMeta': true}));
    t.add(rec('user', 'side', extra: {'isSidechain': true}));
    t.add(rec('user', 'hi', extra: {'uuid': '1'}));
    t.add(rec('user', 'hi', extra: {'uuid': '1'}));
    t.add(rec('assistant', [{'type': 'thinking', 'thinking': ''}]));
    expect(t.items.map((i) => (i as UserMessage).text), ['hi']);
  });

  test('messages picked up mid-turn count as user messages', () {
    final t = AgentTranscript();
    final added = t.add('${jsonEncode({'type': 'attachment', 'attachment': {'type': 'queued_command', 'prompt': 'wait'}})}\n');
    expect(added.single.text, 'wait');
  });

  test('harness records become notes', () {
    final t = AgentTranscript();
    t.add(rec('user', '<command-name>/compact</command-name><command-args>now</command-args>'));
    t.add(rec('user', [{'type': 'text', 'text': '[Request interrupted by user]'}]));
    expect(t.items.map((i) => (i as ChatNote).text), ['/compact now', 'Interrupted']);
  });
}

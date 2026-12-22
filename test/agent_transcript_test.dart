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

  test('Antigravity records: results follow their calls in order', () {
    final t = AgentTranscript();
    String step(int i, String type, Map<String, dynamic> extra) =>
        '${jsonEncode({'step_index': i, 'type': type, 'status': 'DONE', ...extra})}\n';
    t.add(step(0, 'USER_INPUT', {'content': '<USER_REQUEST>\nhi\n</USER_REQUEST>\n<ADDITIONAL_METADATA>x</ADDITIONAL_METADATA>'}));
    t.add(step(1, 'PLANNER_RESPONSE', {'content': 'Sure', 'tool_calls': [
      {'name': 'run_command', 'args': {'CommandLine': '"ls"'}},
      {'name': 'run_command', 'args': {'CommandLine': '"false"'}},
    ]}));
    t.add(step(2, 'GENERIC', {'content': 'Created At: 1\nCompleted At: 2\nfiles', 'exit_code': 0}));
    t.add(step(3, 'GENERIC', {'content': 'Created At: 1\nbad', 'exit_code': 1}));
    expect((t.items[0] as UserMessage).text, 'hi');
    expect((t.items[1] as AssistantMessage).text, 'Sure');
    final a = t.items[2] as ToolCall, b = t.items[3] as ToolCall;
    expect([a.detail, a.result, a.isError], ['ls', 'files', false]);
    expect([b.detail, b.result, b.isError], ['false', 'bad', true]);
  });

  test('harness records become notes', () {
    final t = AgentTranscript();
    t.add(rec('user', '<command-name>/compact</command-name><command-args>now</command-args>'));
    t.add(rec('user', [{'type': 'text', 'text': '[Request interrupted by user]'}]));
    expect(t.items.map((i) => (i as ChatNote).text), ['/compact now', 'Interrupted']);
  });
}

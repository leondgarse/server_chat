import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:server_chat/models/agent_transcript.dart';
import 'package:server_chat/services/agent_chat_service.dart';
import 'package:server_chat/services/codex_script.dart';

void main() {
  const id = '01944344-1111-2222-3333-444444444444';
  late Directory home;
  late File rollout;
  late AgentChatService service;

  String record(String type, Map<String, dynamic> payload) =>
      '${jsonEncode({'type': type, 'payload': payload})}\n';

  String message(String role, String text) => record('response_item', {
    'type': 'message',
    'role': role,
    'content': [
      {
        'type': role == 'assistant' ? 'output_text' : 'input_text',
        'text': text,
      },
    ],
  });

  Future<String> run(String script) async {
    final result = await Process.run(
      'bash',
      ['-c', script],
      environment: {'HOME': home.path, 'CODEX_HOME': home.path},
    );
    expect(result.exitCode, 0, reason: result.stderr.toString());
    return result.stdout as String;
  }

  setUp(() {
    home = Directory.systemTemp.createTempSync('codex test ');
    rollout = File('${home.path}/sessions/2026/03/11/rollout-date-$id.jsonl')
      ..createSync(recursive: true)
      ..writeAsStringSync(
        record('session_meta', {'id': id, 'cwd': home.path}) +
            message('developer', 'hidden') +
            message(
              'user',
              '<environment_context>hidden</environment_context>',
            ) +
            message('user', 'Hello 世界') +
            record('event_msg', {
              'type': 'user_message',
              'message': 'Hello 世界',
            }) +
            message('assistant', 'Hi!') +
            record('response_item', {
              'type': 'function_call',
              'call_id': 't',
              'name': 'exec_command',
              'arguments': jsonEncode({'cmd': 'ls'}),
            }),
      );
    service = AgentChatService(run);
  });
  tearDown(() => home.deleteSync(recursive: true));

  test(
    'Codex history filters by directory and counts real user turns',
    () async {
      final out = await run('$codexScript\ncodex_sessions history "\$HOME" 8');
      expect(out, contains('@@N\tcodex\t1'));
      expect(out, contains('@@S\t$id\t'));
      expect(out, contains('\t1\tcodex\n'));
      expect(out, contains('"customTitle":"Hello '));
      expect(
        await run('$codexScript\ncodex_sessions history / 8'),
        contains('@@N\tcodex\t0'),
      );
    },
  );

  test(
    'Codex polling keeps byte offsets and pairs tools across chunks',
    () async {
      final end = rollout.lengthSync();
      final output = record('response_item', {
        'type': 'function_call_output',
        'call_id': 't',
        'output': 'Process exited with code 1',
      });
      rollout.writeAsStringSync(output.trimRight(), mode: FileMode.append);
      final first = await service.poll(id, provider: 'codex', offset: 0);
      expect(first.chunk!.end, end);
      expect(first.chunk!.lines, isNot(contains('hidden')));
      final transcript = AgentTranscript()..add(first.chunk!.lines);
      expect(transcript.items.length, 3);
      expect((transcript.items.first as UserMessage).text, 'Hello 世界');
      expect((transcript.items[1] as AssistantMessage).text, 'Hi!');
      final tool = transcript.items.last as ToolCall;
      expect(tool.summary, 'ls');
      expect(tool.isRunning, isTrue);
      rollout.writeAsStringSync('\n', mode: FileMode.append);
      final next = await service.poll(id, provider: 'codex', offset: end);
      transcript.add(next.chunk!.lines);
      expect(next.chunk!.end, rollout.lengthSync());
      expect(tool.isRunning, isFalse);
      expect(tool.isError, isTrue);
      expect(transcript.items.length, 3);
    },
  );

  test('Codex refuses to send to a stale pane', () async {
    final agent = AgentChatService.parseAgent(
      '@@R\t%999999|||3|||main\t{"provider":"codex","pid":999999,"sessionId":"$id"}',
    )!;
    expect(agent.provider, 'codex');
    expect(await service.send(agent, 'test'), isNotNull);
  });
}

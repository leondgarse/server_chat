import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:server_chat/models/app_state.dart';
import 'package:server_chat/screens/chat_tab.dart';
import 'package:server_chat/services/ssh_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeSsh extends SSHService {
  String status = 'idle';
  final sent = <String>[];
  final answers = <String>[];
  String dialog = '';
  String transcript = [
    {'type': 'user', 'message': {'content': 'hello'}},
    {'type': 'assistant', 'message': {'content': [
      {'type': 'text', 'text': '**Hi** there'},
      {'type': 'tool_use', 'id': 't', 'name': 'Bash', 'input': {'command': 'ls -la'}},
    ]}},
    {'type': 'user', 'message': {'content': [
      {'type': 'tool_result', 'tool_use_id': 't', 'content': 'file-listing'},
    ]}},
  ].map((r) => '${jsonEncode(r)}\n').join();

  @override
  bool get isConnected => true;
  @override
  String get serverKey => 'u@h:22';
  @override
  Future<String> executeCommandFast(String command) async {
    if (command.contains('paste-buffer')) {
      sent.add(command);
      return '@@OK\n';
    }
    if (command.contains('It was already answered')) {
      answers.add(command);
      status = 'idle';
      return '@@OK\n';
    }
    final row = '@@R\t%1|||0|||main\t${jsonEncode({
      'pid': 7, 'sessionId': 'abc-1', 'name': 'My session', 'cwd': '/w', 'status': status,
      if (status == 'waiting') 'waitingFor': 'permission prompt',
    })}\n';
    if (!command.contains('@@O')) return row;
    final first = command.contains(r'O=$((S-');
    final screen = status == 'waiting' && dialog.isNotEmpty
        ? dialog.split('\n').map((l) => '@@D\t$l\n').join()
        : '';
    return '$row$screen@@O\t${first ? 0 : 500}\t500\n${first ? transcript : ''}';
  }
}

class _FakeState extends AppState {
  final _FakeSsh fake = _FakeSsh();
  @override
  SSHService get sshService => fake;
}

void main() {
  testWidgets('opens a session, sends, and refuses while a prompt is open', (tester) async {
    SharedPreferences.setMockInitialValues({});
    tester.view.physicalSize = const Size(360, 700); // narrow phone
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final state = _FakeState();
    await tester.pumpWidget(ChangeNotifierProvider<AppState>.value(
      value: state,
      child: const MaterialApp(home: ChatTab()),
    ));
    await tester.pump(const Duration(milliseconds: 10));
    await tester.pump();
    await tester.tap(find.text('My session'));
    await tester.pump(const Duration(milliseconds: 10));
    await tester.pump(const Duration(milliseconds: 10));
    expect(find.text('hello'), findsOneWidget);
    expect(find.textContaining('Hi there', findRichText: true), findsWidgets);
    expect(find.text('file-listing'), findsNothing);
    await tester.tap(find.text('Bash'));
    await tester.pump();
    expect(find.text('file-listing'), findsOneWidget);

    await tester.enterText(find.byType(TextField), 'do it');
    await tester.tap(find.byTooltip('Send'));
    await tester.pump();
    await tester.pump();
    expect(state.fake.sent, hasLength(1));
    expect(find.text('Queued'), findsOneWidget);

    state.fake.status = 'waiting';
    await tester.pump(const Duration(seconds: 3));
    await tester.pump();
    expect(find.textContaining('permission prompt'), findsOneWidget);
    await tester.enterText(find.byType(TextField), 'again');
    await tester.tap(find.byTooltip('Send'), warnIfMissed: false);
    await tester.pump();
    expect(state.fake.sent, hasLength(1));

    state.fake.dialog = ' Bash command\n rm x\n Do you want to proceed?\n ❯ 1. Yes\n   2. No\n esc to cancel';
    await tester.pump(const Duration(seconds: 3));
    await tester.pump();
    expect(find.textContaining('rm x'), findsOneWidget);
    await tester.tap(find.text('No'), warnIfMissed: false);
    await tester.pump();
    expect(state.fake.answers, isEmpty, reason: 'locked right after it appears');
    // The lock uses the wall clock.
    await tester.runAsync(() => Future.delayed(const Duration(milliseconds: 750)));
    await tester.pump(const Duration(milliseconds: 750));
    await tester.tap(find.text('No'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(state.fake.answers.single, contains(r'-l 2 &&'));
    expect(find.textContaining('Do you want to proceed?'), findsNothing);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });
}

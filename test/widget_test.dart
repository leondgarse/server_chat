import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:server_chat/models/app_state.dart';
import 'package:server_chat/screens/claude_tab.dart';
import 'package:server_chat/services/ssh_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _AgentSsh extends SSHService {
  final launches = <String>[];

  @override
  bool get isConnected => true;

  @override
  Future<String> executeCommandFast(String command) async {
    if (command.contains('codex_sessions history')) {
      return '@@N\tcodex\t1\n@@S\t01944344-1111-2222-3333-444444444444\t1700000000\t100\t1\tcodex\n'
          '@@T\t"customTitle":"Codex test session"\n';
    }
    if (command.contains('tmux new-window')) launches.add(command);
    return '';
  }
}

class _AgentState extends AppState {
  final fake = _AgentSsh();
  @override
  _AgentSsh get sshService => fake;
}

void main() {
  testWidgets(
    'AGENT launches new and resumed Codex sessions with the configured command',
    (tester) async {
      SharedPreferences.setMockInitialValues({
        'codex_cmd': 'my-codex',
        'claude_rc_skip_perms': true,
      });
      final state = _AgentState();
      await tester.pumpWidget(
        ChangeNotifierProvider<AppState>.value(
          value: state,
          child: const MaterialApp(home: ClaudeTab()),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('CODEX (1)'), findsOneWidget);
      await tester.tap(find.text('Codex test session'));
      await tester.pumpAndSettle();
      expect(find.text('Open chat'), findsOneWidget);
      await tester.tap(find.text('Resume Codex in tmux'));
      await tester.pumpAndSettle();
      expect(state.sshService.launches.single, contains('my-codex resume '));

      await tester.tap(find.text('New'));
      await tester.pumpAndSettle();
      expect(find.text('Codex'), findsOneWidget);
      await tester.tap(find.text('Start'));
      await tester.pumpAndSettle();
      expect(state.sshService.launches, hasLength(2));
      expect(state.sshService.launches.last, contains('my-codex;'));
      for (final command in state.sshService.launches) {
        expect(command, isNot(contains('--remote-control')));
        expect(command, isNot(contains('--dangerously-skip-permissions')));
      }
    },
  );

  testWidgets('AGENT offers to resume an exited session in chat', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final state = _AgentState();
    await tester.pumpWidget(
      ChangeNotifierProvider<AppState>.value(
        value: state,
        child: const MaterialApp(home: ClaudeTab()),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Codex test session'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Resume in chat'));
    await tester.pumpAndSettle();
    final request = state.chatRequest!;
    expect(request.resume, isTrue);
    expect(request.provider, 'codex');
    expect(request.path, isNotEmpty);
    expect(state.homeTab, AppState.chatTabIndex);
    expect(state.sshService.launches, isEmpty, reason: 'CHAT starts it');
  });
}

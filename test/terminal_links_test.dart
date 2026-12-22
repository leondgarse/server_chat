import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:server_chat/utils/terminal_links.dart';
import 'package:server_chat/widgets/terminal_link_tap.dart';
import 'package:xterm/xterm.dart';

const login = 'https://claude.ai/oauth/authorize?code=true&client_id=9d1c250a-e61b-44d9-88ed-5944d1962f5e'
    '&response_type=code&redirect_uri=https%3A%2F%2Fconsole.example.com%2Fcallback&scope=org%3Acreate&state=abc-XYZ_123';

Terminal term(String text, {int cols = 40, int rows = 24}) =>
    Terminal()..resize(cols, rows)..write(text);
String hard(String s, int width, [String indent = '']) =>
    [for (var i = 0; i < s.length; i += width) indent + s.substring(i, i + width > s.length ? s.length : i + width)].join('\r\n');

void main() {
  String? at(Terminal t, int x, int y) => terminalUrlAt(t, CellOffset(x, y));

  test('URL the terminal wrapped, from any row', () {
    final t = term('Open:\r\n$login\r\n\r\nPaste code here');
    for (var y = 1; y <= login.length ~/ 40; y++) {
      expect(at(t, 3, y), login, reason: 'row $y');
    }
    expect(at(t, 2, 0), isNull);
    expect(at(t, 2, 7), isNull);
  });

  test('URL an app broke with newlines, with and without indent', () {
    expect(at(term('Open:\r\n${hard(login, 40)}\r\n\r\nPaste'), 5, 3), login);
    final t = term('Open:\r\n${hard(login, 36, '  ')}\r\n\r\nPaste');
    expect(at(t, 5, 1), login);
    expect(at(t, 5, 4), login);
  });

  test('following text is not swallowed', () {
    final url = 'https://example.com/${'a' * 20}'; // exactly one full row
    expect(at(term('$url\r\nthen do this'), 5, 0), url);
    expect(at(term('see https://a.io/x\r\nnext'), 6, 0), 'https://a.io/x');
    expect(at(term('$url\r\nhttps://b.io'), 5, 0), url);
  });

  test('sentence punctuation is dropped, balanced brackets stay', () {
    final t = term('(see https://a.io/x_(y)). ok');
    expect(at(t, 10, 0), 'https://a.io/x_(y)');
    expect(at(t, 27, 0), isNull);
  });

  test('stays inside the tapped tmux pane', () {
    final t = term('left text │https://ex.com/aaaaaaaaaaaaaa\r\nmore      │bbbbbb', cols: 40);
    expect(at(t, 15, 0), 'https://ex.com/aaaaaaaaaaaaaabbbbbb');
    expect(at(t, 2, 1), isNull);
  });

  test('wide characters before the URL do not shift it', () {
    expect(at(term('打开 https://a.io/x'), 6, 0), 'https://a.io/x');
  });

  testWidgets('tapping a link offers to open it, tapping elsewhere does not', (tester) async {
    final t = Terminal();
    final controller = TerminalController();
    final key = GlobalKey<TerminalViewState>();
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: TerminalLinkTap(
          terminal: t,
          controller: controller,
          viewKey: key,
          child: TerminalView(t, key: key, controller: controller, padding: const EdgeInsets.all(4)),
        ),
      ),
    ));
    t.write('hello\r\nhttps://a.io/x');
    await tester.pump();
    final cell = key.currentState!.renderTerminal.cellSize;
    final origin = tester.getTopLeft(find.byType(TerminalView)) + const Offset(4, 4);
    await tester.tapAt(origin + Offset(cell.width * 2.5, cell.height * 0.5));
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.text('Open in browser'), findsNothing);
    await tester.dragFrom(origin + Offset(cell.width * 3.5, cell.height * 1.5), const Offset(0, 60));
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.text('Open in browser'), findsNothing);

    await tester.tapAt(origin + Offset(cell.width * 3.5, cell.height * 1.5));
    await tester.pumpAndSettle();
    expect(find.text('https://a.io/x'), findsOneWidget);
    expect(find.text('Open in browser'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });
}

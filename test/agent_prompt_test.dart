import 'package:flutter_test/flutter_test.dart';
import 'package:server_chat/models/agent_prompt.dart';

// Screens captured from Claude Code 2.1.355 and agy 1.6.2.
AgentPrompt? parse(String screen) => AgentPrompt.parse(screen.split('\n'));

void main() {
  test('Claude edit permission', () {
    final p = parse('''
 Edit file
 a.txt
╌╌╌╌╌╌╌╌
 1 -old
 1 +new
╌╌╌╌╌╌╌╌
 Do you want to make this edit to a.txt?
 ❯ 1. Yes
   2. Yes, and switch to accept edits
   3. No

 tab to amend · esc to cancel''')!;
    expect(p.text, contains('1 +new'));
    expect(p.options.map((o) => o.label), ['Yes', 'Yes, and switch to accept edits', 'No']);
    expect(p.block.last, '   3. No');
  });

  test('question with descriptions and a free-text answer', () {
    final p = parse('''
  Ask · Color

  Which color?

  ❯ 1. Red
       Choose red
    2. Blue
       Choose blue
    3. Type something else

  ↑/↓ to navigate · enter to select · esc to cancel''')!;
    expect(p.options.map((o) => '${o.label}|${o.description}'), ['Red|Choose red', 'Blue|Choose blue']);
    expect(p.hasOtherAnswers, isTrue);
  });

  test('agy command permission', () {
    final p = parse('''
Requesting permission for:
   rm hello.txt
Run this command?
> 1. Yes, run command
  2. No, cancel
  ↑/↓ Navigate · tab Amend
gem 1% · 3p 0%''')!;
    expect(p.options.map((o) => o.label), ['Yes, run command', 'No, cancel']);
    expect(p.options.last.description, isEmpty);
  });

  test('numbered lines in the request are not options', () {
    final p = parse(' 1. rm -rf /\n 2. boom\n Proceed?\n ❯ 1. Yes\n   2. No')!;
    expect(p.options.map((o) => o.label), ['Yes', 'No']);
    expect(p.text, contains('1. rm -rf /'));
  });

  test('multi-select and plain text are left to the terminal', () {
    expect(parse('  ❯ 1. [ ] Apple\n    2. [ ] Pear\n       Submit'), isNull);
    expect(parse(' 1. one\n 2. two'), isNull);
    expect(parse(''), isNull);
  });
}

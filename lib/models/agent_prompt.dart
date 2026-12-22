class PromptOption {
  final int number;
  final String label;
  final String description;
  PromptOption(this.number, this.label, this.description);
}

/// A dialog (permission, question…) an agent shows in its terminal, read from
/// the screen because it isn't in the session file until it is answered.
class AgentPrompt {
  /// What is being asked, without the options.
  final String text;
  final List<PromptOption> options;

  /// Some answers (free text) can only be given in the terminal.
  final bool hasOtherAnswers;

  /// Screen lines up to the last option. The server compares them with the
  /// screen before pressing a key, so an answer can't reach another dialog.
  final List<String> block;

  AgentPrompt._(this.text, this.options, this.hasOtherAnswers, this.block);

  static final _option = RegExp(r'^\s*([❯>])?\s*(\d+)\.\s+(.+)$');
  static final _hint = RegExp(r'to navigate|navigate ·|to cancel|to amend|to select', caseSensitive: false);
  static final _checkbox = RegExp(r'^\[.?\]|^[☐☑☒◯◉]');
  static final _freeText = RegExp(r'^(type something|write-in|chat about)', caseSensitive: false);

  /// Parses the screen [lines] below the dialog's top rule. Returns null for
  /// anything that isn't a plain pick-one list.
  static AgentPrompt? parse(List<String> lines) {
    // The options are the last run numbered from 1; the text above may hold
    // numbered lines too (e.g. a file being written).
    var first = -1, last = -1, count = 0, cursors = 0;
    for (var i = 0; i < lines.length; i++) {
      final m = _option.firstMatch(lines[i]);
      if (m == null) continue;
      final n = int.parse(m[2]!);
      if (n == 1) {
        first = i;
        count = 0;
        cursors = 0;
      } else if (first < 0 || n != count + 1) {
        first = -1;
        continue;
      }
      count = n;
      last = i;
      if (m[1] != null) cursors++;
    }
    // Exactly one highlighted option marks a real menu.
    if (first < 0 || count < 2 || count > 9 || cursors != 1) return null;

    final options = <PromptOption>[];
    var other = false;
    for (var i = first; i <= last; i++) {
      final m = _option.firstMatch(lines[i]);
      if (m == null) continue;
      final label = m[3]!.trim();
      if (_checkbox.hasMatch(label)) return null;
      if (_freeText.hasMatch(label)) {
        other = true;
        continue;
      }
      // Wrapped text or a description under the option.
      final more = <String>[];
      for (var k = i + 1; k < lines.length; k++) {
        final l = lines[k];
        if (l.trim().isEmpty || _option.hasMatch(l) || _hint.hasMatch(l)) break;
        more.add(l.trim());
      }
      options.add(PromptOption(int.parse(m[2]!), label, more.join(' ')));
    }
    if (options.isEmpty) return null;
    final text = lines
        .take(first)
        .where((l) => !RegExp(r'^\s*╌+\s*$').hasMatch(l))
        .join('\n')
        .replaceAll(RegExp(r'\n{3,}'), '\n\n')
        .replaceAll(RegExp(r'^\n+'), '')
        .trimRight();
    return AgentPrompt._(text, options, other, lines.sublist(0, last + 1));
  }
}

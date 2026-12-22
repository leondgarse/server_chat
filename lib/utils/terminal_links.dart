import 'package:xterm/xterm.dart';

final _url = RegExp(r'''https?://[^\s<>"'`│┃|\\^{}]+''');
final _urlChars = RegExp(r'''^[^\s<>"'`│┃|\\^{}]+$''');

/// The URL under [cell] in [terminal], or null.
String? terminalUrlAt(Terminal terminal, CellOffset cell) {
  final lines = terminal.buffer.lines;
  final width = terminal.viewWidth;
  return urlAt(
    row: cell.y,
    col: cell.x,
    rowCount: lines.length,
    rowText: (y) {
      final line = lines[y];
      return String.fromCharCodes([
        for (var x = 0; x < width; x++)
          // Empty cells and the second half of wide characters are 0.
          x < line.length && line.getCodePoint(x) != 0 ? line.getCodePoint(x) : 0x20,
      ].map((c) => c > 0xFFFF ? 0xFFFD : c)); // one code unit per column
    },
    isWrapped: (y) => lines[y].isWrapped,
  );
}

/// Finds the URL at ([row], [col]), joining the rows it is broken over. The
/// terminal only marks lines it wrapped itself; Claude Code and tmux break long
/// URLs with real newlines, so full rows are joined too when the next row holds
/// nothing but more URL characters. [rowText] has one code unit per column.
String? urlAt({
  required int row,
  required int col,
  required int rowCount,
  required String Function(int) rowText,
  required bool Function(int) isWrapped,
}) {
  if (row < 0 || row >= rowCount) return null;
  final tapped = rowText(row);
  if (col < 0 || col >= tapped.length) return null;
  // Stay inside the tmux pane that was tapped.
  final border = RegExp('[│┃]');
  final left = col == 0 ? 0 : tapped.lastIndexOf(border, col - 1) + 1;
  final next = tapped.indexOf(border, col);
  final right = next < 0 ? tapped.length : next;
  String pane(int y) => rowText(y).substring(left, right);

  bool continues(int y) {
    if (y <= 0 || y >= rowCount) return false;
    final above = pane(y - 1).trimRight();
    final below = pane(y).trim();
    if (above.isEmpty || below.isEmpty) return false;
    if (isWrapped(y) && left == 0 && right == tapped.length) return true;
    // Apps may keep a small right margin.
    return above.length >= right - left - 4 &&
        _urlChars.hasMatch(above.trimLeft().split(' ').last) &&
        _urlChars.hasMatch(below) &&
        !below.startsWith('http');
  }

  const maxRows = 60;
  var first = row, last = row;
  while (row - first < maxRows && continues(first)) {
    first--;
  }
  while (last - row < maxRows && continues(last + 1)) {
    last++;
  }

  final text = StringBuffer();
  var position = -1;
  for (var y = first; y <= last; y++) {
    var part = pane(y);
    var indent = 0;
    if (y > first && !isWrapped(y)) indent = part.length - part.trimLeft().length;
    // A wrapped row is full; otherwise drop the margin before joining.
    if (y == last || !isWrapped(y + 1)) part = part.trimRight();
    if (y == row) {
      final x = col - left;
      if (x < indent || x >= part.length) return null;
      position = text.length + x - indent;
    }
    text.write(part.substring(indent));
  }
  for (final m in _url.allMatches(text.toString())) {
    final url = _trimEnd(m[0]!);
    if (position >= m.start && position < m.start + url.length) return url;
  }
  return null;
}

/// Drops punctuation that belongs to the sentence, not the URL.
String _trimEnd(String url) {
  while (url.isNotEmpty) {
    final c = url[url.length - 1];
    final open = {')': '(', ']': '['}[c];
    final drop = open == null
        ? '.,;:!?*'.contains(c)
        : c.allMatches(url).length > open.allMatches(url).length;
    if (!drop) break;
    url = url.substring(0, url.length - 1);
  }
  return url;
}

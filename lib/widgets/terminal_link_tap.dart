import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:xterm/xterm.dart';
import '../utils/terminal_links.dart';
import 'link_sheet.dart';

/// Offers to open the link when one is tapped in the [TerminalView] below.
/// Works on raw pointers because the pinned xterm never calls its `onTapUp`.
class TerminalLinkTap extends StatefulWidget {
  final Terminal terminal;
  final TerminalController controller;

  /// Key of the [TerminalView] in [child].
  final GlobalKey<TerminalViewState> viewKey;
  final Widget child;

  const TerminalLinkTap({
    super.key,
    required this.terminal,
    required this.controller,
    required this.viewKey,
    required this.child,
  });

  @override
  State<TerminalLinkTap> createState() => _TerminalLinkTapState();
}

class _TerminalLinkTapState extends State<TerminalLinkTap> {
  int _pointers = 0;

  /// Null when the current touch can't be a tap any more.
  PointerDownEvent? _down;

  void _onUp(PointerUpEvent e) {
    _pointers = 0;
    final down = _down;
    _down = null;
    if (down == null ||
        down.pointer != e.pointer ||
        e.timeStamp - down.timeStamp > const Duration(milliseconds: 400) ||
        (e.position - down.position).distance > kTouchSlop) {
      return;
    }
    final view = widget.viewKey.currentState;
    if (view == null) return;
    final render = view.renderTerminal;
    final url = terminalUrlAt(widget.terminal, render.getCellOffset(render.globalToLocal(e.position)));
    if (url == null) return;
    view.closeKeyboard();
    showLinkSheet(context, url);
  }

  @override
  Widget build(BuildContext context) => Listener(
        onPointerDown: (e) {
          _pointers++;
          // A pinch, a right click, or a tap that only clears the selection.
          final tap = _pointers == 1 &&
              e.buttons == kPrimaryButton &&
              widget.controller.selection == null;
          _down = tap ? e : null;
        },
        onPointerUp: _onUp,
        onPointerCancel: (_) {
          _pointers = 0;
          _down = null;
        },
        child: widget.child,
      );
}

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';

/// Shows [url] in full with Open / Copy. Terminal output and replies aren't
/// trusted, so a link never opens from a single tap.
Future<void> showLinkSheet(BuildContext context, String url) {
  final messenger = ScaffoldMessenger.of(context);
  final uri = Uri.tryParse(url);
  final canOpen = uri != null && (uri.isScheme('https') || uri.isScheme('http'));

  Future<void> open() async {
    var ok = false;
    try {
      ok = await launchUrl(uri!, mode: LaunchMode.externalApplication);
    } catch (_) {}
    if (!ok) messenger.showSnackBar(const SnackBar(content: Text('No browser could open this link')));
  }

  return showModalBottomSheet<void>(
    context: context,
    showDragHandle: true,
    isScrollControlled: true,
    builder: (ctx) => SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          ConstrainedBox(
            constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(ctx).height * 0.4),
            child: SingleChildScrollView(
              child: SelectableText(url, style: const TextStyle(fontFamily: 'monospace', fontSize: 13)),
            ),
          ),
          const SizedBox(height: 16),
          Row(children: [
            Expanded(
              child: OutlinedButton.icon(
                icon: const Icon(Icons.copy, size: 18),
                label: const Text('Copy'),
                onPressed: () {
                  Clipboard.setData(ClipboardData(text: url));
                  Navigator.pop(ctx);
                  messenger.showSnackBar(
                      const SnackBar(content: Text('Link copied'), duration: Duration(seconds: 1)));
                },
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: FilledButton.icon(
                icon: const Icon(Icons.open_in_browser, size: 18),
                label: const Text('Open in browser'),
                onPressed: canOpen
                    ? () {
                        Navigator.pop(ctx);
                        open();
                      }
                    : null,
              ),
            ),
          ]),
        ]),
      ),
    ),
  );
}

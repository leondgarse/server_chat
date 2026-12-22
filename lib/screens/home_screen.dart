import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../models/app_state.dart';
import 'chat_tab.dart';
import 'file_edit_tab.dart';
import 'claude_tab.dart';
import 'pty_tab.dart';
import 'tmux_tab.dart';

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});
  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  late final List<Widget> _tabs;

  @override
  void initState() {
    super.initState();
    _tabs = [
      const FileEditTab(),
      const PtyTab(),
      const ChatTab(),
      const ClaudeTab(),
      const TmuxTab(),
    ];
    WidgetsBinding.instance.addPostFrameCallback((_) => _tryAutoConnect());
  }

  Future<File?> _findExternalBackupFile() async {
    if (Platform.isAndroid) {
      final f = File('/storage/emulated/0/Download/server_chat_servers.json');
      if (await f.exists()) return f;
    } else {
      final home = Platform.environment['HOME'];
      if (home != null && home.isNotEmpty) {
        final f = File('$home/.config/server_chat/server_chat_servers.json');
        if (await f.exists()) return f;
      }
    }
    return null;
  }

  Future<void> _tryAutoConnect() async {
    final state = context.read<AppState>();
    if (state.isConnected || state.isConnecting) return;
    try {
      final dir = await getApplicationDocumentsDirectory();
      final file = File('${dir.path}/ssh_config.json');
      if (!await file.exists()) {
        // Attempt auto-restore from external backup after reinstall
        try {
          final backup = await _findExternalBackupFile();
          if (backup != null) {
            final raw = await backup.readAsString();
            final data = jsonDecode(raw) as Map<String, dynamic>;
            await file.writeAsString(raw);
            final prefs = await SharedPreferences.getInstance();
            if (data['profiles'] is Map &&
                (prefs.getString('ssh_profiles') ?? '').isEmpty) {
              await prefs.setString(
                'ssh_profiles',
                jsonEncode(data['profiles']),
              );
            }
          }
        } catch (_) {}
      }
      if (!await file.exists()) return;
      final j = jsonDecode(await file.readAsString()) as Map<String, dynamic>;
      if (!mounted) return;
      await state.connectFromConfig(j);
    } catch (_) {}
  }

  @override
  Widget build(BuildContext context) {
    final state = context.watch<AppState>();
    return Scaffold(
      body: IndexedStack(index: state.homeTab, children: _tabs),
      bottomNavigationBar: _TabBar(
        selectedIndex: state.homeTab,
        onSelect: state.setHomeTab,
      ),
    );
  }
}

class _TabBar extends StatelessWidget {
  const _TabBar({required this.selectedIndex, required this.onSelect});

  final int selectedIndex;
  final ValueChanged<int> onSelect;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final accent = theme.brightness == Brightness.dark
        ? const Color(0xFFA7B9FF)
        : colors.primary;
    return DecoratedBox(
      decoration: BoxDecoration(
        border: Border(top: BorderSide(color: colors.onSurface.withValues(alpha: 0.12))),
      ),
      child: Padding(
        padding: const EdgeInsets.only(top: 1),
        child: NavigationBarTheme(
          data: NavigationBarThemeData(
            iconTheme: WidgetStateProperty.resolveWith(
              (states) => IconThemeData(
                size: 22,
                color: states.contains(WidgetState.selected)
                    ? accent
                    : colors.onSurfaceVariant,
              ),
            ),
            labelTextStyle: WidgetStateProperty.resolveWith(
              (states) => TextStyle(
                fontSize: 11,
                fontWeight: states.contains(WidgetState.selected)
                    ? FontWeight.w700
                    : FontWeight.w500,
                color: states.contains(WidgetState.selected)
                    ? accent
                    : colors.onSurfaceVariant,
              ),
            ),
          ),
          child: NavigationBar(
            selectedIndex: selectedIndex,
            onDestinationSelected: onSelect,
            height: 66,
            elevation: 0,
            backgroundColor: theme.scaffoldBackgroundColor,
            indicatorColor: accent.withValues(alpha: 0.14),
            destinations: const [
              NavigationDestination(
                icon: Icon(Icons.folder_outlined),
                selectedIcon: Icon(Icons.folder),
                label: 'FILES',
              ),
              NavigationDestination(icon: Icon(Icons.terminal), label: 'PTY'),
              NavigationDestination(
                icon: Icon(Icons.chat_bubble_outline),
                selectedIcon: Icon(Icons.chat_bubble),
                label: 'CHAT',
              ),
              NavigationDestination(
                icon: Icon(Icons.smart_toy_outlined),
                selectedIcon: Icon(Icons.smart_toy),
                label: 'AGENT',
              ),
              NavigationDestination(
                icon: Icon(Icons.view_agenda_outlined),
                selectedIcon: Icon(Icons.view_agenda),
                label: 'TMUX',
              ),
            ],
          ),
        ),
      ),
    );
  }
}

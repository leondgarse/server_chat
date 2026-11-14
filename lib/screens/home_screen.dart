import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../models/app_state.dart';
import 'terminal_tab.dart';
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
  int _currentIndex = 0;

  late final List<Widget> _tabs;

  @override
  void initState() {
    super.initState();
    _tabs = [
      const TerminalTab(),
      const FileEditTab(),
      const PtyTab(),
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
                  'ssh_profiles', jsonEncode(data['profiles']));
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
    return Scaffold(
      body: IndexedStack(index: _currentIndex, children: _tabs),
      bottomNavigationBar: BottomNavigationBar(
        currentIndex: _currentIndex,
        onTap: (index) => setState(() => _currentIndex = index),
        type: BottomNavigationBarType.fixed,
        items: const [
          BottomNavigationBarItem(icon: Icon(Icons.code),       label: 'SHELL'),
          BottomNavigationBarItem(icon: Icon(Icons.folder),     label: 'FILES'),
          BottomNavigationBarItem(icon: Icon(Icons.terminal),   label: 'PTY'),
          BottomNavigationBarItem(icon: Icon(Icons.smart_toy),  label: 'AGENT'),
          BottomNavigationBarItem(icon: Icon(Icons.view_agenda),label: 'TMUX'),
        ],
      ),
    );
  }
}

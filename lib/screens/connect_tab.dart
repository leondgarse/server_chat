import 'dart:convert';
import 'dart:io';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:path_provider/path_provider.dart';
import '../models/app_state.dart';
import '../utils/theme.dart';
import '../widgets/theme_switch_button.dart';

class ConnectTab extends StatefulWidget {
  const ConnectTab({super.key});

  @override
  State<ConnectTab> createState() => _ConnectTabState();
}

class _ConnectTabState extends State<ConnectTab> {
  final _hostController = TextEditingController();
  final _portController = TextEditingController(text: '22');
  final _userController = TextEditingController();
  final _passController = TextEditingController();
  final _keyController  = TextEditingController();
  final List<_TunnelRow> _tunnelRows = [];

  // Jump host (ProxyJump) — connect to the target through a bastion server.
  bool _useJump = false;
  final _jumpHostController = TextEditingController();
  final _jumpPortController = TextEditingController(text: '22');
  final _jumpUserController = TextEditingController();
  final _jumpPassController = TextEditingController();
  final _jumpKeyController  = TextEditingController();

  // Saved named profiles  { name: {host,port,user,pass,key} }
  Map<String, Map<String, String>> _profiles = {};
  /// Name of the profile currently loaded into the form — the bottom Update
  /// button acts on this one, and its card is highlighted in the list.
  String? _selectedProfile;
  /// Profile card currently swiped open to show its Delete button.
  String? _swipedProfile;

  @override
  void initState() {
    super.initState();
    _loadAll();
  }

  @override
  void dispose() {
    _hostController.dispose();
    _portController.dispose();
    _userController.dispose();
    _passController.dispose();
    _keyController.dispose();
    _jumpHostController.dispose();
    _jumpPortController.dispose();
    _jumpUserController.dispose();
    _jumpPassController.dispose();
    _jumpKeyController.dispose();
    for (final r in _tunnelRows) r.dispose();
    super.dispose();
  }

  // ─── Persistence ───────────────────────────────────────────────────────────

  Future<File> _getConfigFile() async {
    final dir = await getApplicationDocumentsDirectory();
    return File('${dir.path}/ssh_config.json');
  }

  Future<File?> _getExternalBackupFile({bool createDir = false}) async {
    try {
      if (Platform.isAndroid) {
        final dir = Directory('/storage/emulated/0/Download');
        if (await dir.exists()) {
          return File('${dir.path}/server_chat_servers.json');
        }
      } else {
        final home = Platform.environment['HOME'];
        if (home != null && home.isNotEmpty) {
          final dir = Directory('$home/.config/server_chat');
          if (createDir && !await dir.exists()) {
            await dir.create(recursive: true);
          }
          if (createDir || await dir.exists()) {
            return File('${dir.path}/server_chat_servers.json');
          }
        }
      }
    } catch (_) {}
    return null;
  }

  Map<String, dynamic> _buildFullSnapshot() => {
        ..._currentConfig,
        'profiles': _profiles,
      };

  Future<void> _syncExternalBackup() async {
    final payload = const JsonEncoder.withIndent('  ').convert(_buildFullSnapshot());
    try {
      final file = await _getConfigFile();
      await file.writeAsString(payload);
    } catch (_) {}
    try {
      final ext = await _getExternalBackupFile(createDir: true);
      if (ext != null) {
        await ext.writeAsString(payload);
      }
    } catch (_) {}
  }

  Future<bool> _applyBackupJson(String raw) async {
    final j = jsonDecode(raw) as Map<String, dynamic>;
    final prefs = await SharedPreferences.getInstance();
    Map<String, Map<String, String>> loadedProfiles = {};
    if (j['profiles'] is Map) {
      final pMap = j['profiles'] as Map;
      loadedProfiles = pMap.map(
        (k, v) => MapEntry(
          k.toString(),
          (v as Map).map((pk, pv) => MapEntry(pk.toString(), pv?.toString() ?? '')),
        ),
      );
      await prefs.setString('ssh_profiles', jsonEncode(loadedProfiles));
    }
    final cfg = {
      for (final e in j.entries)
        if (e.value is String) e.key: e.value as String,
    };
    for (final e in cfg.entries) {
      await prefs.setString(e.key, e.value);
    }
    if (mounted) {
      setState(() {
        if ((cfg['host'] ?? '').isNotEmpty || _hostController.text.isEmpty) {
          _applyConfig({..._currentConfig, ...cfg});
        }
        if (loadedProfiles.isNotEmpty) {
          _profiles = {..._profiles, ...loadedProfiles};
        }
      });
    }
    await _syncExternalBackup();
    return true;
  }

  Future<void> _loadAll() async {
    final prefs = await SharedPreferences.getInstance();

    // Load last-used connection
    try {
      final file = await _getConfigFile();
      if (await file.exists()) {
        final j = jsonDecode(await file.readAsString()) as Map<String, dynamic>;
        if (mounted) {
          setState(() {
            _applyConfig({
              for (final e in j.entries)
                if (e.value is! Map) e.key: '${e.value ?? ''}',
            });
            if (j['profiles'] is Map && _profiles.isEmpty) {
              final decoded = j['profiles'] as Map;
              _profiles = decoded.map((k, v) =>
                  MapEntry(k.toString(), Map<String, String>.from(v as Map)));
            }
          });
        }
      }
    } catch (_) {
      try {
        if (mounted) setState(() {
          _applyConfig({
            for (final k in _currentConfig.keys)
              if (prefs.getString(k) != null) k: prefs.getString(k)!,
          });
        });
      } catch (_) {}
    }

    // Load named profiles
    try {
      final raw = prefs.getString('ssh_profiles');
      if (raw != null) {
        final decoded = jsonDecode(raw) as Map<String, dynamic>;
        if (mounted && decoded.isNotEmpty) {
          setState(() {
            _profiles = decoded.map((k, v) =>
              MapEntry(k, Map<String, String>.from(v as Map)));
          });
        }
      }
    } catch (_) {}

    // If both last-used and profiles are empty (e.g. fresh reinstall), try external backup
    if (_hostController.text.isEmpty && _profiles.isEmpty) {
      try {
        final ext = await _getExternalBackupFile();
        if (ext != null && await ext.exists()) {
          await _applyBackupJson(await ext.readAsString());
        }
      } catch (_) {}
    }
  }

  /// Current form as the persisted config map (ssh_config.json / profile).
  Map<String, String> get _currentConfig => {
    'host':     _hostController.text,
    'port':     _portController.text,
    'user':     _userController.text,
    'pass':     _passController.text,
    'key':      _keyController.text,
    'tunnels':  _tunnelsString,
    'jump':     _useJump ? '1' : '0',
    'jumpHost': _jumpHostController.text,
    'jumpPort': _jumpPortController.text,
    'jumpUser': _jumpUserController.text,
    'jumpPass': _jumpPassController.text,
    'jumpKey':  _jumpKeyController.text,
  };

  /// Fill the form from a config map. Call inside setState.
  void _applyConfig(Map<String, String> p) {
    _hostController.text = p['host'] ?? '';
    _portController.text = p['port'] ?? '22';
    _userController.text = p['user'] ?? '';
    _passController.text = p['pass'] ?? '';
    _keyController.text  = p['key']  ?? '';
    _loadTunnelRows(p['tunnels'] ?? '');
    _useJump = p['jump'] == '1';
    _jumpHostController.text = p['jumpHost'] ?? '';
    _jumpPortController.text = (p['jumpPort'] ?? '').isEmpty ? '22' : p['jumpPort']!;
    _jumpUserController.text = p['jumpUser'] ?? '';
    _jumpPassController.text = p['jumpPass'] ?? '';
    _jumpKeyController.text  = p['jumpKey']  ?? '';
  }

  Future<void> _saveLastUsed() async {
    final config = _currentConfig;
    try {
      final prefs = await SharedPreferences.getInstance();
      config.forEach((k, v) => prefs.setString(k, v));
    } catch (_) {}
    await _syncExternalBackup();
  }

  Future<void> _saveProfilesToPrefs() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('ssh_profiles', jsonEncode(_profiles));
    } catch (_) {}
    await _syncExternalBackup();
  }

  Future<void> _showAbout() async {
    final info = await PackageInfo.fromPlatform();
    if (!mounted) return;
    showAboutDialog(
      context: context,
      applicationName: 'TermiConnect',
      applicationVersion: 'Version ${info.version} (${info.buildNumber})',
      applicationIcon: const Icon(Icons.terminal, color: Color(0xFF0D33F2)),
    );
  }

  Future<void> _exportServers() async {
    await _syncExternalBackup();
    final ext = await _getExternalBackupFile(createDir: true);
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(ext != null
            ? 'Backed up ${_profiles.length} saved connection(s) to ${ext.path}'
            : 'Saved server configuration'),
      ),
    );
  }

  Future<void> _importServers() async {
    // 1. Try direct read from standard backup path first
    try {
      final ext = await _getExternalBackupFile();
      if (ext != null && await ext.exists()) {
        final raw = await ext.readAsString();
        if (raw.trim().isNotEmpty) {
          await _applyBackupJson(raw);
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(content: Text('Restored from ${ext.path}')),
            );
          }
          return;
        }
      }
    } catch (_) {
      // On Android 11+ after uninstall/reinstall with a new UID, direct File read
      // of Download/server_chat_servers.json may require system file picker.
    }

    // 2. Fallback to FilePicker (works across any Android Scoped Storage UID change)
    try {
      final result = await FilePicker.platform.pickFiles(
        type: FileType.custom,
        allowedExtensions: ['json'],
        withData: true,
      );
      if (result == null || result.files.isEmpty) return;
      final picked = result.files.single;
      final raw = picked.bytes != null
          ? utf8.decode(picked.bytes!)
          : (picked.path != null ? await File(picked.path!).readAsString() : '');
      if (raw.trim().isEmpty) return;
      await _applyBackupJson(raw);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Imported ${_profiles.length} connection(s)')),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Import failed: $e')),
        );
      }
    }
  }

  void _loadProfile(String name) {
    final p = _profiles[name];
    if (p == null) return;
    setState(() {
      _selectedProfile = name;
      _applyConfig(p);
    });
  }

  /// Overwrite the loaded profile with the form as-is (e.g. after editing
  /// only its tunnels) — no name dialog.
  Future<void> _updateSelectedProfile() async {
    final name = _selectedProfile;
    if (name == null) return;
    setState(() => _profiles[name] = _currentConfig);
    await _saveProfilesToPrefs();
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Updated "$name"'), duration: const Duration(seconds: 1)));
    }
  }

  Future<void> _saveProfileDialog() async {
    final nameCtrl = TextEditingController();
    // Suggest a name from host+user
    if (_hostController.text.isNotEmpty) {
      nameCtrl.text = '${_userController.text}@${_hostController.text}';
    }
    final name = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Save Connection'),
        content: TextField(
          controller: nameCtrl,
          autofocus: true,
          decoration: const InputDecoration(labelText: 'Profile name'),
          onSubmitted: (v) => Navigator.pop(ctx, v.trim()),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
          ElevatedButton(
            onPressed: () => Navigator.pop(ctx, nameCtrl.text.trim()),
            child: const Text('Save'),
          ),
        ],
      ),
    );
    if (name == null || name.isEmpty) return;
    setState(() {
      _profiles[name] = _currentConfig;
    });
    _selectedProfile = name;
    await _saveProfilesToPrefs();
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Saved "$name"')));
    }
  }

  /// Deterministic avatar colour derived from the profile name, so each
  /// contact keeps a stable colour across restarts.
  static const _avatarColors = [
    Color(0xFF0d33f2), Color(0xFF00897B), Color(0xFF6A1B9A),
    Color(0xFFD84315), Color(0xFF00838F), Color(0xFFAD1457),
    Color(0xFF2E7D32), Color(0xFF4527A0),
  ];

  static Color _avatarColor(String name) {
    if (name.isEmpty) return _avatarColors.first;
    var hash = 0;
    for (final unit in name.codeUnits) {
      hash = (hash * 31 + unit) & 0x7fffffff;
    }
    return _avatarColors[hash % _avatarColors.length];
  }

  /// First letter of the profile name, used as the avatar glyph.
  static String _avatarLetter(String name) {
    final trimmed = name.trim();
    if (trimmed.isEmpty) return '?';
    return trimmed.characters.first.toUpperCase();
  }

  /// Contact-list style row: avatar + name/details and a Connect action;
  /// swipe left to reveal Delete.
  Widget _buildProfileTile(String name) {
    final p = _profiles[name]!;
    final color = _avatarColor(name);
    final selected = _selectedProfile == name;
    final card = Card(
      elevation: 0,
      margin: const EdgeInsets.symmetric(vertical: 4),
      // The selected card is what the bottom Update button saves into, so
      // make the selection visible rather than implicit.
      color: selected
          ? AppTheme.primaryBlue.withValues(alpha: 0.08)
          : null,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(
          color: selected ? AppTheme.primaryBlue : Theme.of(context).dividerColor,
          width: selected ? 1.5 : 1,
        ),
      ),
      child: ListTile(
        contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
        leading: CircleAvatar(
          radius: 22,
          backgroundColor: color,
          child: Text(
            _avatarLetter(name),
            style: const TextStyle(
              color: Colors.white,
              fontSize: 18,
              fontWeight: FontWeight.bold,
            ),
          ),
        ),
        title: Text(name,
            style: const TextStyle(fontWeight: FontWeight.w600),
            overflow: TextOverflow.ellipsis),
        subtitle: Text(
          '${p['user']}@${p['host']}:${p['port']}'
          '${p['jump'] == '1' ? '  via ${p['jumpHost']}' : ''}',
          style: const TextStyle(fontSize: 12),
          overflow: TextOverflow.ellipsis,
        ),
        // Tap still just fills the form, as before.
        onTap: () {
          if (_swipedProfile != null) setState(() => _swipedProfile = null);
          _loadProfile(name);
        },
        trailing: IconButton(
          icon: const Icon(Icons.link, size: 22),
          color: AppTheme.primaryBlue,
          tooltip: 'Connect to $name',
          onPressed: () => _connectToProfile(name),
        ),
      ),
    );
    return _SwipeToReveal(
      key: ValueKey('swipe-$name'),
      open: _swipedProfile == name,
      onOpenChanged: (o) => setState(() {
        if (o) {
          _swipedProfile = name;
        } else if (_swipedProfile == name) {
          _swipedProfile = null;
        }
      }),
      action: _SwipeDeleteButton(onTap: () {
        setState(() => _swipedProfile = null);
        _confirmDeleteProfile(name);
      }),
      child: card,
    );
  }

  /// Load a profile into the form and immediately connect with it.
  Future<void> _connectToProfile(String name) async {
    _loadProfile(name);
    if (!mounted) return;
    await _connect(context);
  }

  /// Deleting is destructive and no longer sits under the thumb, so confirm.
  Future<void> _confirmDeleteProfile(String name) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Delete connection?'),
        content: Text('"$name" will be removed from saved connections.'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Cancel')),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Delete', style: TextStyle(color: Colors.red)),
          ),
        ],
      ),
    );
    if (ok == true) await _deleteProfile(name);
  }

  Future<void> _deleteProfile(String name) async {
    setState(() {
      _profiles.remove(name);
      if (_selectedProfile == name) _selectedProfile = null;
    });
    await _saveProfilesToPrefs();
  }

  // ─── Connect ───────────────────────────────────────────────────────────────

  Future<void> _connect(BuildContext context) async {
    final state = Provider.of<AppState>(context, listen: false);
    if (_hostController.text.isEmpty || _userController.text.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Hostname and Username are required')));
      return;
    }
    if (_useJump && _jumpHostController.text.trim().isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Jump host address is required (or turn the jump host off)')));
      return;
    }
    await _saveLastUsed();
    await state.connectFromConfig(_currentConfig);
    if (!context.mounted) return;
    if (state.isConnected) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Connected!')));
      _showBatteryReminderOnce(context);
    }
  }

  Future<void> _showBatteryReminderOnce(BuildContext context) async {
    if (!Platform.isAndroid) return;
    final prefs = await SharedPreferences.getInstance();
    if (prefs.getBool('battery_reminder_shown') == true) return;
    await prefs.setBool('battery_reminder_shown', true);
    if (!context.mounted) return;
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Allow Background Activity'),
        content: const Text(
          'To prevent SSH sessions from being killed in the background:\n\n'
          '1. Open Settings → Apps → TermiConnect → Battery\n'
          '2. Set to "Unrestricted" or "Allow all background activity"\n\n'
          'Some devices have a separate Battery Management screen — find TermiConnect there and allow all background activity.\n\n'
          'This is required for stable long-running sessions.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('Got it'),
          ),
        ],
      ),
    );
  }

  // ─── UI ────────────────────────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    final state = Provider.of<AppState>(context);

    if (state.lastError != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || state.lastError == null) return;
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('Error: ${state.lastError}')));
        state.clearError();
      });
    }

    return Scaffold(
      appBar: AppBar(
        // Flexible + ellipsis so the title never runs under the actions on
        // narrow phones.
        title: const Row(mainAxisSize: MainAxisSize.min, children: [
          Icon(Icons.terminal, color: Color(0xFF0D33F2)),
          SizedBox(width: 8),
          Flexible(child: Text('TermiConnect', overflow: TextOverflow.ellipsis)),
        ]),
        actions: [
          const ThemeSwitchButton(),
          PopupMenuButton<String>(
            tooltip: 'More',
            onSelected: (v) => switch (v) {
              'backup' => _exportServers(),
              'restore' => _importServers(),
              _ => _showAbout(),
            },
            itemBuilder: (_) => const [
              PopupMenuItem(
                value: 'backup',
                child: ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(Icons.upload_file_outlined),
                  title: Text('Backup servers'),
                  subtitle: Text('Downloads/server_chat_servers.json'),
                ),
              ),
              PopupMenuItem(
                value: 'restore',
                child: ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(Icons.download_outlined),
                  title: Text('Restore servers'),
                ),
              ),
              PopupMenuDivider(),
              PopupMenuItem(
                value: 'about',
                child: ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(Icons.info_outline),
                  title: Text('About'),
                ),
              ),
            ],
          ),
        ],
      ),
      body: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [

            // ── Connected banner ──────────────────────────────────────────
            if (state.isConnected) ...[
              Container(
                padding: const EdgeInsets.all(16),
                decoration: BoxDecoration(
                  color: Colors.green.withValues(alpha: 0.1),
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: Colors.green.withValues(alpha: 0.3)),
                ),
                child: Row(children: [
                  const Icon(Icons.check_circle, color: Colors.green),
                  const SizedBox(width: 12),
                  Expanded(child: Text(state.jumpLabel == null
                      ? 'Connected to ${_hostController.text}'
                      : 'Connected to ${_hostController.text}\nvia ${state.jumpLabel}')),
                  TextButton(
                    onPressed: () async {
                      final ok = await showDialog<bool>(
                        context: context,
                        builder: (c) => AlertDialog(
                          title: const Text('Disconnect?'),
                          actions: [
                            TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('Cancel')),
                            TextButton(onPressed: () => Navigator.pop(c, true),
                                child: const Text('Disconnect', style: TextStyle(color: Colors.red))),
                          ],
                        ),
                      );
                      if (ok == true && mounted) state.disconnect();
                    },
                    child: const Text('DISCONNECT', style: TextStyle(color: Colors.red)),
                  ),
                ]),
              ),
              if (state.showBatteryHint) ...[
                const SizedBox(height: 12),
                Container(
                  padding: const EdgeInsets.fromLTRB(16, 12, 8, 8),
                  decoration: BoxDecoration(
                    color: Colors.orange.withValues(alpha: 0.1),
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(color: Colors.orange.withValues(alpha: 0.35)),
                  ),
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    const Row(children: [
                      Icon(Icons.battery_alert, color: Colors.orange, size: 20),
                      SizedBox(width: 8),
                      Expanded(child: Text('Keep tunnels working in the background',
                          style: TextStyle(fontWeight: FontWeight.w600))),
                    ]),
                    const SizedBox(height: 6),
                    const Text(
                      'Battery optimization can pause the app when you switch away or the '
                      'screen is off — local port tunnels then stop and the connection may drop. '
                      'In App info → Battery, choose "Unrestricted" (or "Allow background activity").',
                      style: TextStyle(fontSize: 12),
                    ),
                    Row(mainAxisAlignment: MainAxisAlignment.end, children: [
                      TextButton(onPressed: state.dismissBatteryHint, child: const Text('Dismiss')),
                      FilledButton.tonal(
                        onPressed: state.openAppSettings,
                        child: const Text('Open settings'),
                      ),
                    ]),
                  ]),
                ),
              ],
              const SizedBox(height: 24),
            ],

            // ── Saved profiles ────────────────────────────────────────────
            if (_profiles.isNotEmpty) ...[
              const Text('SAVED CONNECTIONS',
                  style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold, letterSpacing: 1.5)),
              const SizedBox(height: 4),
              const Text('Tap to load into the form  •  tap the link icon to connect',
                  style: TextStyle(fontSize: 11, color: Colors.grey)),
              const SizedBox(height: 8),
              ..._profiles.keys.map(_buildProfileTile),
              const Divider(),
              const SizedBox(height: 8),
            ],

            // ── Form ──────────────────────────────────────────────────────
            // Connect for a hand-typed (unsaved) connection lives here — the
            // saved cards each have their own link button.
            Row(children: [
              const Text('SSH CONNECTION',
                  style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold, letterSpacing: 1.5)),
              const Spacer(),
              ElevatedButton.icon(
                onPressed: state.isConnecting || state.isConnected
                    ? null
                    : () => _connect(context),
                icon: state.isConnecting
                    ? const SizedBox(
                        width: 16, height: 16,
                        child: CircularProgressIndicator(color: Colors.white, strokeWidth: 2))
                    : const Icon(Icons.bolt, size: 18),
                label: Text(state.isConnecting ? 'CONNECTING…' : 'CONNECT'),
              ),
            ]),
            const SizedBox(height: 16),
            Row(children: [
              Expanded(
                flex: 3,
                child: TextField(
                  controller: _hostController,
                  onChanged: (_) => setState(() {}),
                  decoration: const InputDecoration(
                      labelText: 'Hostname / IP', prefixIcon: Icon(Icons.dns)),
                ),
              ),
              const SizedBox(width: 16),
              Expanded(
                flex: 1,
                child: TextField(
                  controller: _portController,
                  keyboardType: TextInputType.number,
                  decoration: const InputDecoration(labelText: 'Port'),
                ),
              ),
            ]),
            const SizedBox(height: 16),
            Row(children: [
              Expanded(
                child: TextField(
                  controller: _userController,
                  decoration: const InputDecoration(
                      labelText: 'Username', prefixIcon: Icon(Icons.person)),
                ),
              ),
              const SizedBox(width: 16),
              Expanded(
                child: TextField(
                  controller: _passController,
                  obscureText: true,
                  decoration: const InputDecoration(
                      labelText: 'Password', prefixIcon: Icon(Icons.lock)),
                ),
              ),
            ]),
            const SizedBox(height: 16),
            TextField(
              controller: _keyController,
              maxLines: 4,
              decoration: const InputDecoration(
                  labelText: 'SSH Private Key (optional)',
                  alignLabelWithHint: true),
            ),
            const SizedBox(height: 24),

            // ── Jump host (ProxyJump) ──────────────────────────────────────
            _buildJumpSection(),
            const SizedBox(height: 24),

            // ── Local port tunnels ─────────────────────────────────────────
            Row(children: [
              const Expanded(
                child: Text('LOCAL TUNNELS',
                    style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold, letterSpacing: 1.5)),
              ),
              TextButton.icon(
                onPressed: () => setState(() => _tunnelRows.add(_TunnelRow())),
                icon: const Icon(Icons.add, size: 16),
                label: const Text('Add'),
              ),
            ]),
            if (_tunnelRows.isEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 4),
                child: Text(
                  'No tunnels configured',
                  style: TextStyle(fontSize: 12, color: Colors.grey.shade500),
                ),
              ),
            ..._tunnelRows.asMap().entries.map((e) {
              final i = e.key;
              final row = e.value;
              return Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Row(children: [
                  Expanded(
                    child: TextField(
                      controller: row.local,
                      keyboardType: TextInputType.number,
                      decoration: const InputDecoration(
                        labelText: 'Local port',
                        contentPadding: EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                      ),
                    ),
                  ),
                  const Padding(
                    padding: EdgeInsets.symmetric(horizontal: 8),
                    child: Icon(Icons.arrow_forward, size: 16, color: Colors.grey),
                  ),
                  Expanded(
                    child: TextField(
                      controller: row.remote,
                      keyboardType: TextInputType.number,
                      decoration: const InputDecoration(
                        labelText: 'Remote port',
                        contentPadding: EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                      ),
                    ),
                  ),
                  IconButton(
                    icon: const Icon(Icons.remove_circle_outline, color: Colors.red, size: 20),
                    onPressed: () => setState(() {
                      _tunnelRows[i].dispose();
                      _tunnelRows.removeAt(i);
                    }),
                    visualDensity: VisualDensity.compact,
                  ),
                ]),
              );
            }),

            const SizedBox(height: 24),

            // ── Buttons ───────────────────────────────────────────────────
            // CONNECT lives on each saved-connection card and Delete is a
            // swipe-left on the card. With a profile loaded, the main action
            // saves straight back into it (e.g. after editing only tunnels).
            Row(children: [
              if (_selectedProfile != null) ...[
                Expanded(
                  child: FilledButton.icon(
                    onPressed: _updateSelectedProfile,
                    icon: const Icon(Icons.save_outlined, size: 18),
                    label: Text('Update "${_selectedProfile!}"',
                        overflow: TextOverflow.ellipsis),
                  ),
                ),
                const SizedBox(width: 12),
                OutlinedButton.icon(
                  onPressed: _saveProfileDialog,
                  icon: const Icon(Icons.bookmark_add_outlined, size: 18),
                  label: const Text('Save as…'),
                ),
              ] else
                Expanded(
                  child: OutlinedButton.icon(
                    onPressed: _saveProfileDialog,
                    icon: const Icon(Icons.bookmark_add_outlined, size: 18),
                    label: const Text('Save'),
                  ),
                ),
            ]),
          ],
        ),
      ),
    );
  }

  // ── Jump host section ───────────────────────────────────────────────────────

  static bool _isPrivateHost(String h) {
    h = h.trim();
    if (h == 'localhost' || h.endsWith('.local') || h.endsWith('.lan')) return true;
    final p = h.split('.').map(int.tryParse).toList();
    if (p.length != 4 || p.any((x) => x == null)) return false;
    final a = p[0]!, b = p[1]!;
    return a == 10 || a == 127 || (a == 192 && b == 168) || (a == 172 && b >= 16 && b <= 31) ||
        (a == 100 && b >= 64 && b <= 127);
  }

  /// Jump host private while the target isn't → almost certainly filled in
  /// the wrong way round.
  bool get _looksReversed =>
      _isPrivateHost(_jumpHostController.text) && !_isPrivateHost(_hostController.text);

  /// Exchange the server fields with the jump-host fields.
  void _swapJump() {
    setState(() {
      void sw(TextEditingController a, TextEditingController b) {
        final t = a.text;
        a.text = b.text;
        b.text = t;
      }
      // An empty jump user means "same as target" — make it explicit first.
      if (_jumpUserController.text.trim().isEmpty) {
        _jumpUserController.text = _userController.text;
      }
      if (_jumpPassController.text.isEmpty && _jumpKeyController.text.isEmpty) {
        _jumpPassController.text = _passController.text;
        _jumpKeyController.text = _keyController.text;
      }
      sw(_hostController, _jumpHostController);
      sw(_portController, _jumpPortController);
      sw(_userController, _jumpUserController);
      sw(_passController, _jumpPassController);
      sw(_keyController, _jumpKeyController);
    });
    ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
        content: Text('Swapped — tap Connect, and save the profile again to keep it')));
  }

  Widget _buildJumpSection() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(children: [
          const Expanded(
            child: Text('JUMP HOST',
                style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold, letterSpacing: 1.5)),
          ),
          Switch(
            value: _useJump,
            onChanged: (v) => setState(() => _useJump = v),
          ),
        ]),
        Text(
          _useJump
              ? 'Order: this phone → JUMP HOST (first server you ssh into) → server above '
                '(the inner one, as seen from the jump host). Like ssh -J jump inner.'
              : 'Reach an inner server through a public bastion (like ssh -J).',
          style: TextStyle(fontSize: 12, color: Colors.grey.shade500),
        ),
        if (_useJump && _looksReversed) ...[
          const SizedBox(height: 8),
          Container(
            padding: const EdgeInsets.all(8),
            decoration: BoxDecoration(
              color: Colors.orange.withValues(alpha: 0.12),
              borderRadius: BorderRadius.circular(8),
            ),
            child: Row(children: [
              const Icon(Icons.warning_amber_rounded, color: Colors.orange, size: 18),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  'Looks reversed: the jump host ${_jumpHostController.text.trim()} is a private '
                  'address, so this device can\'t reach it directly. The jump host should be '
                  'the public server.',
                  style: const TextStyle(fontSize: 12),
                ),
              ),
              TextButton(onPressed: _swapJump, child: const Text('Swap')),
            ]),
          ),
        ],
        if (_useJump) ...[
          const SizedBox(height: 16),
          Row(children: [
            Expanded(
              flex: 3,
              child: TextField(
                controller: _jumpHostController,
                onChanged: (_) => setState(() {}),
                decoration: const InputDecoration(
                    labelText: 'Jump host / IP (first hop)', prefixIcon: Icon(Icons.alt_route)),
              ),
            ),
            const SizedBox(width: 16),
            Expanded(
              flex: 1,
              child: TextField(
                controller: _jumpPortController,
                keyboardType: TextInputType.number,
                decoration: const InputDecoration(labelText: 'Port'),
              ),
            ),
          ]),
          const SizedBox(height: 16),
          Row(children: [
            Expanded(
              child: TextField(
                controller: _jumpUserController,
                decoration: const InputDecoration(
                    labelText: 'Username',
                    hintText: 'same as target',
                    prefixIcon: Icon(Icons.person_outline)),
              ),
            ),
            const SizedBox(width: 16),
            Expanded(
              child: TextField(
                controller: _jumpPassController,
                obscureText: true,
                decoration: const InputDecoration(
                    labelText: 'Password', prefixIcon: Icon(Icons.lock_outline)),
              ),
            ),
          ]),
          const SizedBox(height: 16),
          TextField(
            controller: _jumpKeyController,
            maxLines: 3,
            decoration: const InputDecoration(
                labelText: 'Jump host private key (optional)',
                helperText: 'Leave password and key empty to reuse the target\'s credentials',
                alignLabelWithHint: true),
          ),
          Align(
            alignment: Alignment.centerRight,
            child: TextButton.icon(
              onPressed: _swapJump,
              icon: const Icon(Icons.swap_vert, size: 18),
              label: const Text('Swap with server above'),
            ),
          ),
        ],
      ],
    );
  }

  // ── Tunnel helpers ──────────────────────────────────────────────────────────

  /// Serialises tunnel rows as "localPort:localhost:remotePort\n…"
  String get _tunnelsString => _tunnelRows
      .where((r) => r.local.text.trim().isNotEmpty && r.remote.text.trim().isNotEmpty)
      .map((r) => '${r.local.text.trim()}:localhost:${r.remote.text.trim()}')
      .join('\n');

  /// Populates [_tunnelRows] from the stored string format.
  void _loadTunnelRows(String raw) {
    for (final r in _tunnelRows) r.dispose();
    _tunnelRows.clear();
    for (final line in raw.split('\n')) {
      final s = line.trim();
      if (s.isEmpty) continue;
      final parts = s.split(':');
      if (parts.length < 3) continue;
      _tunnelRows.add(_TunnelRow(
        local: parts[0],
        remote: parts.last,
      ));
    }
  }
}

// ── Tunnel row model ──────────────────────────────────────────────────────────

/// Horizontal swipe-left reveals [action] behind [child]; releasing past
/// half the action width snaps open, otherwise it snaps shut.
class _SwipeToReveal extends StatefulWidget {
  final Widget child;
  final Widget action;
  final bool open;
  final ValueChanged<bool> onOpenChanged;
  static const double actionWidth = 88;

  const _SwipeToReveal({
    super.key,
    required this.child,
    required this.action,
    required this.open,
    required this.onOpenChanged,
  });

  @override
  State<_SwipeToReveal> createState() => _SwipeToRevealState();
}

class _SwipeToRevealState extends State<_SwipeToReveal> {
  /// 0 = closed, -actionWidth = fully open. Non-null only while dragging.
  double? _dragDx;

  double get _dx => _dragDx ?? (widget.open ? -_SwipeToReveal.actionWidth : 0);

  @override
  Widget build(BuildContext context) {
    const w = _SwipeToReveal.actionWidth;
    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      onHorizontalDragStart: (_) => setState(() => _dragDx = _dx),
      onHorizontalDragUpdate: (d) =>
          setState(() => _dragDx = ((_dragDx ?? 0) + d.delta.dx).clamp(-w * 1.2, 0.0)),
      onHorizontalDragEnd: (d) {
        final v = d.primaryVelocity ?? 0;
        final open = v < -300 || (v <= 300 && _dx < -w / 2);
        setState(() => _dragDx = null);
        if (open != widget.open) widget.onOpenChanged(open);
      },
      child: Stack(children: [
        // Only painted while slid — the selected card is translucent and
        // would otherwise show the red button through it.
        if (_dx < 0) Positioned.fill(
          child: Padding(
            // Match the Card's vertical margin so the button lines up.
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Align(
              alignment: Alignment.centerRight,
              child: SizedBox(width: w, child: widget.action),
            ),
          ),
        ),
        AnimatedContainer(
          duration: _dragDx == null ? const Duration(milliseconds: 180) : Duration.zero,
          curve: Curves.easeOut,
          transform: Matrix4.translationValues(_dx, 0, 0),
          child: widget.child,
        ),
      ]),
    );
  }
}

class _SwipeDeleteButton extends StatelessWidget {
  final VoidCallback onTap;
  const _SwipeDeleteButton({required this.onTap});

  @override
  Widget build(BuildContext context) {
    return Material(
      color: Colors.red,
      borderRadius: BorderRadius.circular(12),
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: onTap,
        child: const Column(mainAxisAlignment: MainAxisAlignment.center, children: [
          Icon(Icons.delete_outline, color: Colors.white),
          SizedBox(height: 2),
          Text('Delete', style: TextStyle(color: Colors.white, fontSize: 12, fontWeight: FontWeight.w600)),
        ]),
      ),
    );
  }
}

class _TunnelRow {
  final TextEditingController local;
  final TextEditingController remote;

  _TunnelRow({String local = '', String remote = ''})
      : local  = TextEditingController(text: local),
        remote = TextEditingController(text: remote);

  void dispose() {
    local.dispose();
    remote.dispose();
  }
}

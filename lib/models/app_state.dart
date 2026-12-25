import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:wakelock_plus/wakelock_plus.dart';
import '../services/ssh_service.dart';
import '../services/foreground_keepalive.dart';

typedef ChatRequest = ({
  int serial,
  String sessionId,
  String title,
  String provider,
  String path,
  bool resume,
});

class AppState extends ChangeNotifier with WidgetsBindingObserver {
  final SSHService sshService = SSHService();

  static const _batteryChannel = MethodChannel('com.mobilecoder.server_chat/battery');

  AppState() {
    sshService.onDisconnected = _onUnexpectedDisconnect;
    _loadThemeMode();
    WidgetsBinding.instance.addObserver(this);
    refreshBatteryState();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Back from system settings (or just reopened): re-check the battery state.
    if (state != AppLifecycleState.resumed) return;
    refreshBatteryState();
    if (isConnected) {
      // The connection often dies while the phone sleeps: find out now.
      sshService.checkAlive(timeout: const Duration(seconds: 6));
    } else if (_dropped && !isConnecting) {
      // Don't sit out the backoff, and try again if the attempts ran out.
      _reconnectTimer?.cancel();
      _reconnectAttempts = 0;
      _doAutoReconnect();
    }
  }

  // ── Theme ──────────────────────────────────────────────────────────────────

  ThemeMode _themeMode = ThemeMode.system;
  ThemeMode get themeMode => _themeMode;

  Future<void> _loadThemeMode() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final val = prefs.getString('theme_mode') ?? 'system';
      _themeMode = val == 'light'
          ? ThemeMode.light
          : val == 'dark'
              ? ThemeMode.dark
              : ThemeMode.system;
      notifyListeners();
    } catch (_) {}
  }

  Future<void> setThemeMode(ThemeMode mode) async {
    _themeMode = mode;
    notifyListeners();
    try {
      final prefs = await SharedPreferences.getInstance();
      final val = mode == ThemeMode.light
          ? 'light'
          : mode == ThemeMode.dark
              ? 'dark'
              : 'system';
      await prefs.setString('theme_mode', val);
    } catch (_) {}
  }

  // ── Navigation ─────────────────────────────────────────────────────────────

  static const chatTabIndex = 2;
  static const agentTabIndex = 3;

  int _homeTab = chatTabIndex;
  int get homeTab => _homeTab;

  void setHomeTab(int index) {
    _homeTab = index;
    notifyListeners();
  }

  /// Session another tab asked the Chat tab to open; `serial` tells repeated
  /// requests for the same session apart.
  ChatRequest? _chatRequest;
  ChatRequest? get chatRequest => _chatRequest;

  /// [path] is the folder the session belongs to. [resume] also starts it when
  /// it isn't running.
  void openChat(String sessionId, String title,
      {String provider = 'claude', String path = '', bool resume = false}) {
    _chatRequest = (
      serial: (_chatRequest?.serial ?? 0) + 1,
      sessionId: sessionId,
      title: title,
      provider: provider,
      path: path,
      resume: resume,
    );
    setHomeTab(chatTabIndex);
  }

  // ── Connection state ───────────────────────────────────────────────────────

  bool _isConnecting = false;
  bool get isConnecting => _isConnecting;

  bool get isConnected => sshService.isConnected;

  String? _lastError;
  String? get lastError => _lastError;

  // Path context for Claude
  String _currentPath = '/';
  String get currentPath => _currentPath;

  // ── Auto-reconnect ─────────────────────────────────────────────────────────

  /// Whether to auto-reconnect when the connection is lost unexpectedly.
  bool autoReconnect = true;

  /// True while waiting to retry (between attempts).
  bool get isReconnecting => _reconnectTimer != null && !isConnected && !isConnecting;

  int _reconnectAttempts = 0;
  static const _maxReconnectAttempts = 8;
  Timer? _reconnectTimer;

  /// The connection was lost and not restored or closed by the user since.
  bool _dropped = false;

  void _onUnexpectedDisconnect() {
    _currentPath = '/';
    try { WakelockPlus.disable(); } catch (_) {}
    notifyListeners();
    if (autoReconnect) {
      _dropped = true;
      _scheduleReconnect();
    }
  }

  void _scheduleReconnect() {
    if (_reconnectAttempts >= _maxReconnectAttempts) {
      _reconnectAttempts = 0;
      // Give up: tear down the foreground notification too.
      ForegroundKeepalive.stop();
      return;
    }
    _reconnectTimer?.cancel();
    // Exponential backoff: 2s, 4s, 8s, 16s, 30s, 30s, 30s, 30s
    final delaySec = _reconnectAttempts < 4
        ? (2 << _reconnectAttempts)   // 2, 4, 8, 16
        : 30;
    _reconnectAttempts++;
    _reconnectTimer = Timer(Duration(seconds: delaySec), _doAutoReconnect);
  }

  Future<void> _doAutoReconnect() async {
    debugPrint('AppState: auto-reconnect attempt $_reconnectAttempts at ${DateTime.now().toIso8601String()}');
    if (isConnected || isConnecting) {
      _reconnectAttempts = 0;
      return;
    }
    try {
      final dir = await getApplicationDocumentsDirectory();
      final file = File('${dir.path}/ssh_config.json');
      if (!await file.exists()) return;
      final j = jsonDecode(await file.readAsString()) as Map<String, dynamic>;
      if (!await connectFromConfig(j)) return;
      if (isConnected) {
        _reconnectAttempts = 0;
      } else {
        _scheduleReconnect();
      }
    } catch (_) {
      _scheduleReconnect();
    }
  }

  // ── Battery optimization ───────────────────────────────────────────────────

  // The foreground service keeps the process alive, but OEM battery savers
  // (ColorOS, MIUI…) can still freeze it with the screen off. The direct
  // "ignore battery optimizations" dialog needs a permission Play restricts,
  // so we only show a hint (Connect tab) that opens the app's settings page.

  /// True on Android while the system still battery-optimizes this app and
  /// the user hasn't dismissed the hint.
  bool get showBatteryHint => _batteryOptimized && !_batteryHintDismissed;
  bool _batteryOptimized = false;
  bool _batteryHintDismissed = false;

  Future<void> refreshBatteryState() async {
    if (!Platform.isAndroid) return;
    try {
      final exempt = await _batteryChannel
              .invokeMethod<bool>('isIgnoringBatteryOptimizations') ?? false;
      final prefs = await SharedPreferences.getInstance();
      final dismissed = prefs.getBool('battery_hint_dismissed') ?? false;
      if (exempt == !_batteryOptimized && dismissed == _batteryHintDismissed) return;
      _batteryOptimized = !exempt;
      _batteryHintDismissed = dismissed;
      notifyListeners();
    } catch (_) {}
  }

  /// Open this app's system settings (Battery → Unrestricted /
  /// Allow background activity).
  Future<void> openAppSettings() async {
    if (!Platform.isAndroid) return;
    try { await _batteryChannel.invokeMethod('openAppSettings'); } catch (_) {}
  }

  Future<void> dismissBatteryHint() async {
    _batteryHintDismissed = true;
    notifyListeners();
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool('battery_hint_dismissed', true);
    } catch (_) {}
  }

  // ── Connect / Disconnect ───────────────────────────────────────────────────

  /// Connect using a saved config map (the `ssh_config.json` / profile format).
  /// Returns false if the config lacks a host or user.
  Future<bool> connectFromConfig(Map<String, dynamic> j) async {
    String str(String k) => (j[k] as String? ?? '').trim();
    String? opt(String k) => (j[k] as String? ?? '').isNotEmpty ? j[k] as String : null;
    final host = str('host');
    final user = str('user');
    if (host.isEmpty || user.isEmpty) return false;
    final tunnels = str('tunnels');
    SSHJumpHost? jump;
    if (str('jump') == '1' && str('jumpHost').isNotEmpty) {
      final jumpPass = opt('jumpPass');
      final jumpKey  = opt('jumpKey');
      final reuse = jumpPass == null && jumpKey == null;
      jump = SSHJumpHost(
        host: str('jumpHost'),
        port: int.tryParse(str('jumpPort')) ?? 22,
        username: str('jumpUser').isNotEmpty ? str('jumpUser') : user,
        // No jump credentials given → reuse the target's password/key.
        password: reuse ? opt('pass') : jumpPass,
        privateKey: reuse ? opt('key') : jumpKey,
      );
    }
    await connect(
      host,
      int.tryParse(str('port')) ?? 22,
      user,
      opt('pass'),
      opt('key'),
      tunnels: tunnels.isNotEmpty ? tunnels : null,
      jump: jump,
    );
    return true;
  }

  /// Bumped on every successful connect. Tabs holding server-bound state (PTY
  /// shell, tmux list, open file…) compare it to notice a switch to another
  /// server, which never passes through a visible "disconnected" state.
  int get connectionId => _connectionId;
  int _connectionId = 0;

  /// "via user@bastion" label for the current connection, or null if direct.
  String? get jumpLabel => _jumpLabel;
  String? _jumpLabel;

  Future<void> connect(String host, int port, String username, String? password, String? privateKey, {String? tunnels, SSHJumpHost? jump}) async {
    _reconnectTimer?.cancel();
    if (sshService.isConnected) {
      // Switching servers: close the old one (SSHService.disconnect() doesn't
      // fire onDisconnected, so no auto-reconnect to the old server).
      sshService.disconnect();
      _jumpLabel = null;
    }
    _isConnecting = true;
    _lastError = null;
    notifyListeners();

    try {
      await sshService.connect(
        host: host,
        port: port,
        username: username,
        password: password,
        privateKey: privateKey,
        tunnels: tunnels,
        jump: jump,
      );

      if (sshService.isConnected) {
        _connectionId++;
        _jumpLabel = jump == null ? null : '${jump.username}@${jump.host}';
        _currentPath = sshService.homeDir;
        _reconnectAttempts = 0;
        _dropped = false;
        try { await WakelockPlus.enable(); } catch (_) {}
        // Start the foreground service so the OS keeps our process alive
        // (and the SSH socket open) even when the app is backgrounded.
        ForegroundKeepalive.start(host: host, username: username);
      }
    } catch (e) {
      _lastError = e.toString();
    } finally {
      _isConnecting = false;
      notifyListeners();
    }
  }

  void disconnect() {
    // Cancel any pending reconnect — this is intentional.
    _reconnectTimer?.cancel();
    _reconnectAttempts = 0;
    _dropped = false;
    // SSHService.disconnect() sets _client=null before closing, so
    // _handleUnexpectedDisconnect() becomes a no-op and onDisconnected is never called.
    sshService.disconnect();
    try { WakelockPlus.disable(); } catch (_) {}
    ForegroundKeepalive.stop();
    notifyListeners();
  }

  /// Set cwd directly with an already-resolved absolute path (no SSH round-trip).
  void setCurrentPath(String path) {
    _currentPath = path;
    notifyListeners();
  }

  /// Validate and update cwd via SSH (for user-typed paths from the UI).
  Future<void> updatePath(String path) async {
    if (!isConnected) return;
    try {
      final result = await sshService.executeCommand('cd "$path" && pwd');
      if (result.trim().isNotEmpty && !result.toLowerCase().contains('no such file')) {
        _currentPath = result.trim();
        notifyListeners();
      } else {
        _lastError = "Invalid path: $path";
        notifyListeners();
      }
    } catch (e) {
      _lastError = "Error updating path: $e";
      notifyListeners();
    }
  }

  void clearError() {
    _lastError = null;
    notifyListeners();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _reconnectTimer?.cancel();
    super.dispose();
  }
}

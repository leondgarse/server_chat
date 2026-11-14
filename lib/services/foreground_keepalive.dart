import 'package:flutter/foundation.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';

/// Wraps flutter_foreground_task to keep our SSH session alive while the app
/// is backgrounded. Without this, Android can kill the process under memory
/// pressure or aggressive battery savers, causing silent disconnects.
///
/// Strategy: when an SSH connection succeeds, start a foreground service with
/// a persistent notification. When the user disconnects (or the connection
/// drops permanently), stop the service. The service does no real work itself
/// — it just elevates the app's process priority so Android keeps us alive.
class ForegroundKeepalive {
  static bool _initialized = false;

  /// Idempotent init. Safe to call multiple times.
  static Future<void> init() async {
    if (_initialized) return;
    _initialized = true;
    FlutterForegroundTask.initCommunicationPort();
    FlutterForegroundTask.init(
      androidNotificationOptions: AndroidNotificationOptions(
        channelId: 'termiconnect_keepalive',
        channelName: 'TermiConnect Connection',
        channelDescription:
            'Persistent notification shown while connected to an SSH server.',
        channelImportance: NotificationChannelImportance.LOW,
        priority: NotificationPriority.LOW,
      ),
      iosNotificationOptions: const IOSNotificationOptions(),
      foregroundTaskOptions: ForegroundTaskOptions(
        eventAction: ForegroundTaskEventAction.nothing(),
        autoRunOnBoot: false,
        autoRunOnMyPackageReplaced: false,
        allowWakeLock: true,
        allowWifiLock: true,
      ),
    );
  }

  /// Start (or update) the foreground service with the connection's host info.
  static Future<void> start({required String host, required String username}) async {
    await init();
    // Request notification permission on Android 13+. No-op on earlier OS.
    final perm = await FlutterForegroundTask.checkNotificationPermission();
    if (perm != NotificationPermission.granted) {
      await FlutterForegroundTask.requestNotificationPermission();
    }
    final isRunning = await FlutterForegroundTask.isRunningService;
    if (isRunning) {
      await FlutterForegroundTask.updateService(
        notificationTitle: 'TermiConnect',
        notificationText: 'Connected to $username@$host',
      );
      return;
    }
    try {
      await FlutterForegroundTask.startService(
        notificationTitle: 'TermiConnect',
        notificationText: 'Connected to $username@$host',
        callback: _foregroundEntrypoint,
      );
    } catch (e) {
      debugPrint('ForegroundKeepalive.start failed: $e');
    }
  }

  /// Stop the foreground service. Safe if it was never started.
  static Future<void> stop() async {
    try {
      if (await FlutterForegroundTask.isRunningService) {
        await FlutterForegroundTask.stopService();
      }
    } catch (e) {
      debugPrint('ForegroundKeepalive.stop failed: $e');
    }
  }
}

/// Entry point for the foreground task isolate. flutter_foreground_task
/// requires a top-level @pragma'd function. We don't run periodic work here
/// — the service exists purely to keep the process alive — so the handler
/// is intentionally empty.
@pragma('vm:entry-point')
void _foregroundEntrypoint() {
  FlutterForegroundTask.setTaskHandler(_NoopTaskHandler());
}

class _NoopTaskHandler extends TaskHandler {
  @override
  Future<void> onStart(DateTime timestamp, TaskStarter starter) async {}
  @override
  void onRepeatEvent(DateTime timestamp) {}
  @override
  Future<void> onDestroy(DateTime timestamp, bool isTimeout) async {}
}

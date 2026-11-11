import 'package:flutter/material.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:provider/provider.dart';
import 'models/app_state.dart';
import 'screens/home_screen.dart';
import 'services/foreground_keepalive.dart';
import 'utils/theme.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  // Initialise the foreground task plugin's communication port early, before
  // any code can call into it. ForegroundKeepalive.init is then idempotent.
  ForegroundKeepalive.init();
  runApp(
    MultiProvider(
      providers: [
        ChangeNotifierProvider(create: (_) => AppState()),
      ],
      child: const ServerChatApp(),
    ),
  );
}

class ServerChatApp extends StatelessWidget {
  const ServerChatApp({super.key});

  @override
  Widget build(BuildContext context) {
    final themeMode = context.watch<AppState>().themeMode;
    // WithForegroundTask wires the platform channel and lets the foreground
    // service notify the UI when the app is detached/restored.
    return WithForegroundTask(
      child: MaterialApp(
        title: 'TermiConnect',
        theme: AppTheme.lightTheme,
        darkTheme: AppTheme.darkTheme,
        themeMode: themeMode,
        home: const HomeScreen(),
      ),
    );
  }
}

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:server_chat/models/app_state.dart';
import 'package:server_chat/screens/home_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  testWidgets(
    'CHAT opens in the center and stays the destination for agent history',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      tester.view.physicalSize = const Size(360, 720);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final state = AppState();
      await tester.pumpWidget(
        ChangeNotifierProvider<AppState>.value(
          value: state,
          child: const MaterialApp(home: HomeScreen()),
        ),
      );
      await tester.pump();
      expect(find.text('Connect to a server'), findsOneWidget);
      expect(tester.getCenter(find.text('CHAT')).dx, closeTo(180, 1));
      expect(
        tester.widget<NavigationBar>(find.byType(NavigationBar)).selectedIndex,
        2,
      );
      await tester.tap(find.text('AGENT'));
      await tester.pump();
      expect(find.text('Agent Sessions'), findsOneWidget);
      state.openChat('id', 'Session', provider: 'codex');
      await tester.pump();
      expect(
        tester.widget<NavigationBar>(find.byType(NavigationBar)).selectedIndex,
        2,
      );
      await tester.pumpWidget(const SizedBox());
    },
  );
}

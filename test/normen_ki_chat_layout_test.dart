import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:aktenwerk/src/features/werkzeuge/normen/normen_screen.dart';

/// Regressionstest: Auf iPhone-Breite (390 px) muss das Eingabefeld des
/// KI-Chats in der Normen-Bibliothek sichtbar und bedienbar sein.
void main() {
  for (final size in const [Size(390, 844), Size(820, 1180), Size(1400, 900)]) {
    testWidgets('KI-Chat-Eingabe sichtbar bei ${size.width.toInt()} px',
        (tester) async {
      SharedPreferences.setMockInitialValues({});
      // physicalSize + DPR 1 → MediaQuery meldet exakt die Gerätebreite.
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(const ProviderScope(
        child: MaterialApp(
          locale: Locale('de'),
          supportedLocales: [Locale('de')],
          localizationsDelegates: [
            GlobalMaterialLocalizations.delegate,
            GlobalWidgetsLocalizations.delegate,
            GlobalCupertinoLocalizations.delegate,
          ],
          home: Scaffold(body: NormenScreen()),
        ),
      ));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      final feld = find.widgetWithText(
        TextField,
        size.width < 1050
            ? 'Frage an alle Normen stellen …'
            : 'Frage an den gesamten Normen-Pool stellen (z. B. „Welche Normen gelten für Geländerhöhe & Feuerverzinkung?") …',
      );
      expect(feld, findsOneWidget);
      final box = tester.getSize(feld);
      expect(box.width, greaterThan(size.width * 0.35),
          reason: 'Eingabefeld zu schmal: ${box.width}px');

      await tester.enterText(feld, 'Geländerhöhe');
      expect(find.text('Geländerhöhe'), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 1));
    });
  }
}

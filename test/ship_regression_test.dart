import 'package:flutter_test/flutter_test.dart';

import 'package:aktenwerk/src/core/ai/gutachten_wizard_ki_service.dart';
import 'package:aktenwerk/src/features/akten/gutachten/gutachten_repository.dart';
import 'package:aktenwerk/src/shared/pdf/gutachten_pdf.dart';

void main() {
  group('Regression: parseGermanOrIsoDouble & KiWizardStammdaten', () {
    test('verfälscht ISO-Dezimalpunkte nicht um Faktor 100', () {
      expect(parseGermanOrIsoDouble('15000.00'), 15000.0);
      expect(parseGermanOrIsoDouble('2500.5'), 2500.5);
      expect(parseGermanOrIsoDouble('15.000,50'), 15000.5);
      expect(parseGermanOrIsoDouble('2500,00'), 2500.0);
      expect(parseGermanOrIsoDouble('15.000'), 15000.0);
      expect(parseGermanOrIsoDouble('1.250.000,75 €'), 1250000.75);
      expect(parseGermanOrIsoDouble(''), isNull);
      expect(parseGermanOrIsoDouble(null), isNull);
      expect(parseGermanOrIsoDouble(42), 42.0);
    });

    test('KiWizardStammdaten.fromJson parst Streitwert & Kostenvorschuss korrekt', () {
      final s = KiWizardStammdaten.fromJson({
        'streitwert': '15000.00',
        'kostenvorschuss': '2.500,00',
      });
      expect(s.streitwert, 15000.0);
      expect(s.kostenvorschuss, 2500.0);
    });
  });

  group('Regression: parseAnlagenSeitenbereich', () {
    test('leere Eingabe bedeutet alle Seiten ohne Fehler', () {
      final r1 = parseAnlagenSeitenbereich('');
      expect(r1.pages, isNull);
      expect(r1.error, isNull);
      final r2 = parseAnlagenSeitenbereich(null);
      expect(r2.pages, isNull);
      expect(r2.error, isNull);
    });

    test('gültige Seitenbereiche werden 0-basiert und sortiert geliefert', () {
      final r = parseAnlagenSeitenbereich('1, 3-5, 2');
      expect(r.error, isNull);
      expect(r.pages, [0, 1, 2, 3, 4]);
    });

    test('ungültige Eingaben liefern Fehler statt still alle Seiten', () {
      for (final bad in ['0', '99-1', 'abc', '1, abc', '0-5']) {
        final r = parseAnlagenSeitenbereich(bad);
        expect(r.error, isNotNull, reason: 'Erwartete Fehler für "$bad"');
        expect(r.pages, isNull);
      }
    });

    test('globales Limit begrenzt Gesamtseitenzahl über mehrere Bereiche auf 100', () {
      final r = parseAnlagenSeitenbereich('1-80, 81-160');
      expect(r.error, isNull);
      expect(r.pages, isNotNull);
      expect(r.pages!.length, 100);
    });
  });

  group('Regression: tokenizeDynamicMathExpression', () {
    test('erkennt Statik- und griechische Brüche inkl. Satzpunkt-Schutz', () {
      final t1 = tokenizeDynamicMathExpression('σ = N / A');
      final f1 = t1.where((t) => t.isFraction).toList();
      expect(f1.length, 1);
      expect(f1.first.num, 'N');
      expect(f1.first.den, 'A');

      final t2 = tokenizeDynamicMathExpression('f = l / 300');
      final f2 = t2.where((t) => t.isFraction).toList();
      expect(f2.length, 1);
      expect(f2.first.num, 'l');
      expect(f2.first.den, '300');

      final t3 = tokenizeDynamicMathExpression('τ / τ_Rd');
      final f3 = t3.where((t) => t.isFraction).toList();
      expect(f3.length, 1);
      expect(f3.first.num, 'τ');
      expect(f3.first.den, 'τ_Rd');

      final t4 = tokenizeDynamicMathExpression('η = 1,57 / 1,44.');
      final f4 = t4.where((t) => t.isFraction).toList();
      expect(f4.length, 1);
      expect(f4.first.num, '1,57');
      expect(f4.first.den, '1,44');
      expect(t4.last.isFraction, isFalse);
      expect(t4.last.text, '.');
    });

    test('schließt Einheiten, Aktenzeichen und Wortpaare sauber aus', () {
      for (final expr in [
        'q_k = 1,0 kN/m',
        'f_y = 235 N/mm²',
        '4 O 218/25',
        'Soll/Ist-Vergleich',
        'DIN EN 1993-1-1/NA',
      ]) {
        final fracs = tokenizeDynamicMathExpression(expr)
            .where((t) => t.isFraction)
            .toList();
        expect(fracs, isEmpty, reason: '"$expr" darf kein Bruch sein');
      }
    });
  });

  group('Regression: GutachtenAnlage Round-Trip', () {
    test('serialisiert und liest seitenbereich & hinweisRot rückwärtskompatibel', () {
      final list = [
        const GutachtenAnlage(
          nr: 1,
          titel: 'DIN EN ISO 1461',
          dokumentId: 42,
          seitenbereich: '1, 14-16',
          hinweisRot: 'Beleg [Q6] · DIN EN ISO 1461 (2022-12)',
        ),
        const GutachtenAnlage(nr: 2, titel: 'Ohne Extras', dokumentId: 43),
      ];
      final encoded = anlagenToJson(list);
      final decoded = anlagenFromJson(encoded);
      expect(decoded.length, 2);
      expect(decoded[0].seitenbereich, '1, 14-16');
      expect(decoded[0].hinweisRot, 'Beleg [Q6] · DIN EN ISO 1461 (2022-12)');
      expect(decoded[1].seitenbereich, isNull);
      expect(decoded[1].hinweisRot, isNull);
    });
  });
}

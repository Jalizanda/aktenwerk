import 'dart:convert';

import 'package:drift/drift.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../data/database/app_database.dart';
import '../../../data/database/database_provider.dart';
import '../akte/beteiligte_tab.dart';
import '../auftraege/auftrag_gm_extras.dart';
import '../auftraege/zusatzfelder.dart';
import '../gerichtssache/beweisfragen.dart';

/// Strukturelles Kurz-/Langlabel der 13 Zöller-Abschnitte (+ Anlagen) —
/// Reihenfolge 1:1 wie in der Original-SV-Software.
class GutachtenAbschnitt {
  /// Interner Key für die JSON-Map (z. B. `s_auftrag`).
  final String key;

  /// Reihenfolge 1–13 bzw. `-1` für Anlagen.
  final int nummer;

  /// Voll ausgeschriebenes Label.
  final String label;

  /// Sektion: 'basis' | 'sachverhalt' | 'abschluss'.
  final String gruppe;

  /// Anzahl Zeilen im Editor.
  final int rows;

  /// Vorgeschlagener Placeholder im Eingabefeld.
  final String? placeholder;

  /// Kategorie-Key für die Textbaustein-Filterung.
  final String textbausteinKategorie;

  const GutachtenAbschnitt({
    required this.key,
    required this.nummer,
    required this.label,
    required this.gruppe,
    required this.rows,
    this.placeholder,
    required this.textbausteinKategorie,
  });
}

/// Die 13 Zöller-Abschnitte + Anlagenverzeichnis.
const List<GutachtenAbschnitt> gutachtenAbschnitte = [
  GutachtenAbschnitt(
    key: 's_auftrag',
    nummer: 1,
    label: 'Auftrag und Beweisthema',
    gruppe: 'basis',
    rows: 5,
    textbausteinKategorie: 'auftrag',
  ),
  GutachtenAbschnitt(
    key: 's_grundlage',
    nummer: 2,
    label: 'Grundlage des Gutachtens',
    gruppe: 'basis',
    rows: 6,
    textbausteinKategorie: 'grundlage',
    placeholder:
        'Ortsbesichtigung, Urkunden, Tech. Empfehlungen, Literatur …',
  ),
  GutachtenAbschnitt(
    key: 's_situation',
    nummer: 3,
    label: 'Allgemeine Angaben zur Situation',
    gruppe: 'basis',
    rows: 5,
    placeholder:
        'Umgebung, Art des Gebäudes, Stockwerke, Lage, Ausrichtung …',
    textbausteinKategorie: 'situation',
  ),
  GutachtenAbschnitt(
    key: 's_objekt',
    nummer: 4,
    label: 'Objektbeschreibung (Konstruktion)',
    gruppe: 'basis',
    rows: 5,
    textbausteinKategorie: 'objekt',
  ),
  GutachtenAbschnitt(
    key: 's_beteiligte_aussagen',
    nummer: 5,
    label: 'Angaben von Beteiligten (Protokoll vor Ort)',
    gruppe: 'basis',
    rows: 3,
    placeholder:
        'Wer hat was wozu gesagt? (sauber abgegrenzt von eigenen Feststellungen)',
    textbausteinKategorie: 'beteiligte',
  ),
  GutachtenAbschnitt(
    key: 's_feststellungen',
    nummer: 6,
    label: 'Tatsächliche Feststellungen / Befund',
    gruppe: 'sachverhalt',
    rows: 8,
    textbausteinKategorie: 'feststellungen',
  ),
  GutachtenAbschnitt(
    key: 's_bewertung',
    nummer: 7,
    label: 'Sachverständige Würdigung / Bewertung',
    gruppe: 'sachverhalt',
    rows: 8,
    textbausteinKategorie: 'bewertung',
  ),
  GutachtenAbschnitt(
    key: 's_maengel',
    nummer: 8,
    label: 'Mängelliste / Schadenspositionen',
    gruppe: 'sachverhalt',
    rows: 5,
    textbausteinKategorie: 'maengel',
  ),
  GutachtenAbschnitt(
    key: 's_massnahmen',
    nummer: 9,
    label: 'Maßnahmen zur Instandsetzung',
    gruppe: 'sachverhalt',
    rows: 5,
    placeholder:
        'Variantenbildung, Vergleich Aufwand/Nutzen, kein Übermaß …',
    textbausteinKategorie: 'massnahmen',
  ),
  GutachtenAbschnitt(
    key: 's_kosten',
    nummer: 10,
    label: 'Kostenschätzung / Mängelbeseitigung',
    gruppe: 'sachverhalt',
    rows: 5,
    textbausteinKategorie: 'kosten',
  ),
  GutachtenAbschnitt(
    key: 's_verantwortlichkeit',
    nummer: 11,
    label: 'Verantwortlichkeit (übliche Maßstäbe)',
    gruppe: 'sachverhalt',
    rows: 5,
    placeholder:
        'Branchenübliche Selbstverständlichkeiten, keine juristische Würdigung …',
    textbausteinKategorie: 'verantwortlichkeit',
  ),
  GutachtenAbschnitt(
    key: 's_beweisfragen',
    nummer: 12,
    label: 'Beantwortung der Beweisfragen',
    gruppe: 'abschluss',
    rows: 6,
    textbausteinKategorie: 'beweisfragen',
  ),
  GutachtenAbschnitt(
    key: 's_fazit',
    nummer: 13,
    label: 'Zusammenfassung / Fazit',
    gruppe: 'abschluss',
    rows: 5,
    textbausteinKategorie: 'fazit',
  ),
  GutachtenAbschnitt(
    key: 's_normenverzeichnis',
    nummer: -2,
    label: 'Normenverzeichnis',
    gruppe: 'abschluss',
    rows: 3,
    placeholder:
        'wird automatisch aus den Normen der Akte gefüllt — keine '
            'manuelle Pflege nötig',
    textbausteinKategorie: 'normen',
  ),
  GutachtenAbschnitt(
    key: 's_anlagen',
    nummer: -1,
    label: 'Anlagenverzeichnis',
    gruppe: 'abschluss',
    rows: 3,
    placeholder:
        'Klick auf „Fotos + Dokumente" oben rechts: Auswahl der Fotos und '
            'Dokumente, die als Anlagen ans Gutachten angehängt werden',
    textbausteinKategorie: 'anlagen',
  ),
];

/// ----------- Vorlagen -----------

const gutachtenVorlagen = <String, Map<String, String>>{
  'bauschaden': {
    's_auftrag':
        'Der Auftraggeber {{auftraggeber}} hat den Sachverständigen mit der Begutachtung des oben genannten Schadens beauftragt. Gegenstand des Auftrags ist die Feststellung von Schadensumfang, -ursache sowie eine Schätzung der Kosten zur Schadensbeseitigung am Objekt {{objekt}}.',
    's_objekt':
        'Bei dem zu begutachtenden Objekt handelt es sich um {{objektart}}, Baujahr {{baujahr}}, gelegen {{objekt}}. Die Begehung erfolgte am {{ortstermin}} in Anwesenheit von …',
    's_feststellungen':
        '1. Beim Ortstermin wurden folgende Feststellungen getroffen:\n\na) …\nb) …\nc) …\n\n2. Eine Lichtbilddokumentation ist als Anlage 1 beigefügt.',
    's_bewertung':
        'Die festgestellten Schäden sind nach Auffassung des Unterzeichners auf folgende Ursachen zurückzuführen:\n\n- …\n- …\n\nEine sach- und fachgerechte Ausführung gemäß dem zum Zeitpunkt der Errichtung anerkannten Stand der Technik liegt insoweit nicht vor.',
    's_maengel':
        'Mangel 1: …\nUrsache: …\nBeseitigung: …\n\nMangel 2: …\nUrsache: …\nBeseitigung: …',
    's_kosten':
        'Die voraussichtlichen Kosten zur sach- und fachgerechten Beseitigung der vorgenannten Mängel werden nach Erfahrungswerten und marktüblichen Preisen wie folgt geschätzt (netto):\n\nPos. 1 …………………………… €\nPos. 2 …………………………… €\n_________________________\nGesamt netto:  ………… €\nzzgl. MwSt. 19 %\nGesamt brutto: ………… €',
    's_fazit':
        'Aufgrund der vorgenannten Feststellungen kommt der Unterzeichner zu folgendem Ergebnis: …',
    's_anlagen':
        'Anlage 1 – Lichtbilddokumentation\nAnlage 2 – Lageplan / Grundriss\nAnlage 3 – Korrespondenz',
  },
  'beweissicherung': {
    's_auftrag':
        'Mit Beweisbeschluss des {{gericht}} vom {{beweisbeschluss1}} (Geschäftszeichen: {{azExtern}}) wurde der Unterzeichner mit der Erstellung eines Sachverständigengutachtens beauftragt. Gegenstand der Begutachtung ist {{betreff}}.',
    's_objekt':
        'Das streitgegenständliche Objekt {{objekt}} ist {{objektart}}, Baujahr {{baujahr}}.',
    's_feststellungen':
        'Die Begehung des Objekts erfolgte am {{ortstermin}}. Anwesend waren neben dem Unterzeichner: …\n\nIm Rahmen der Begehung wurden die folgenden Feststellungen getroffen und photographisch dokumentiert (Anlage 1):\n\na) …\nb) …\nc) …',
    's_bewertung':
        'Eine sachverständige Würdigung der Feststellungen führt zu folgender Bewertung:\n\n…',
    's_beweisfragen':
        'Zur Beantwortung der im Beweisbeschluss gestellten Fragen führt der Unterzeichner aus:\n\nFrage 1: …\nAntwort: …\n\nFrage 2: …\nAntwort: …',
    's_kosten':
        'Die Kosten zur sach- und fachgerechten Beseitigung der festgestellten Mängel werden auf netto …………… € geschätzt.',
    's_fazit': 'Zusammenfassend kommt der Unterzeichner zu folgendem Ergebnis: …',
    's_anlagen':
        'Anlage 1 – Lichtbilddokumentation\nAnlage 2 – Auszug aus dem Beweisbeschluss',
  },
  'maengel': {
    's_auftrag':
        'Der Auftraggeber {{auftraggeber}} hat den Sachverständigen mit der Feststellung und Bewertung von Mängeln am Objekt {{objekt}} beauftragt.',
    's_objekt':
        '{{objektart}}, Baujahr {{baujahr}}, gelegen {{objekt}}.',
    's_feststellungen':
        'Im Rahmen des Ortstermins am {{ortstermin}} wurden folgende Mängel festgestellt: …',
    's_bewertung': 'Die festgestellten Mängel stellen … dar.',
    's_maengel': '1. …\n2. …\n3. …',
    's_kosten':
        'Die Kosten der Mängelbeseitigung werden geschätzt auf …………… € netto.',
    's_anlagen': 'Anlage 1 – Lichtbilddokumentation',
  },
};

/// ----------- Sprach-Check (Zöller-konform) -----------

class SprachRegel {
  final RegExp pattern;
  final String hinweis;
  const SprachRegel(this.pattern, this.hinweis);
}

final List<SprachRegel> sprachRegeln = [
  SprachRegel(
    RegExp(
      r'\b(ordnungsgemäß|fach- und sachgerecht|fachgerecht|sachgerecht|allgemein anerkannte Regeln der Technik)\b',
      caseSensitive: false,
    ),
    'Floskel — bitte konkret beschreiben, welche Regel/welcher Standard verletzt ist.',
  ),
  SprachRegel(
    RegExp(r'\bDIN-gerecht\b', caseSensitive: false),
    '„DIN-gerecht" ist eine Floskel — bitte die konkrete DIN nennen.',
  ),
  SprachRegel(
    RegExp(r'\bIsolierung|isolier(t|en|ung)\b', caseSensitive: false),
    '„Isolierung" ist mehrdeutig — präzise: „Abdichtung" (gegen Wasser), '
        '„Wärmedämmung", „Schalldämmung" oder „elektrische Isolierung".',
  ),
  SprachRegel(
    RegExp(r'\bsanier(en|ung|t)\b', caseSensitive: false),
    '„Sanierung" ist unbestimmt — präziser: „Instandsetzung", '
        '„Modernisierung", „Erneuerung" oder „Wartung".',
  ),
  SprachRegel(
    RegExp(
      r'\b(zunehmende|hinzukommende)\s+Unregelmäßigkeit',
      caseSensitive: false,
    ),
    'Vermeide den Begriff „Unregelmäßigkeit" — siehe Zöller. '
        'Nutze „Mangel" (rechtlich) oder „Fehler" (technisch).',
  ),
  SprachRegel(
    RegExp(
      r'\b(unterzeichnet|der\s+Unterzeichner|Unterfertigte)\b',
      caseSensitive: false,
    ),
    '„Der Unterzeichner" wirkt unpersönlich — laut Zöller besser Ich-Form verwenden.',
  ),
  SprachRegel(
    RegExp(
      r'\bman\s+(stellt|sieht|erkennt|betritt)\b',
      caseSensitive: false,
    ),
    'Vermeide das unpersönliche „man" — passive Form oder Ich-Form ist klarer.',
  ),
  SprachRegel(
    RegExp(
      r'\b(Unparteilichkeit|nach\s+bestem\s+Wissen\s+und\s+Gewissen)\b',
      caseSensitive: false,
    ),
    'Floskel — Unparteilichkeit ist Selbstverständlichkeit; '
        'eine Beteuerung weckt eher Misstrauen.',
  ),
  SprachRegel(
    RegExp(
      r'\b(Haftung|Schuld|Minderung|Verursacher)\b',
      caseSensitive: false,
    ),
    'Juristische Wertung — als Sachverständiger treffen Sie fachliche Feststellungen, keine rechtlichen Urteile.',
  ),
];

class SprachCheckTreffer {
  final String abschnittKey;
  final String abschnittLabel;
  final String fundstelle;
  final String hinweis;
  const SprachCheckTreffer({
    required this.abschnittKey,
    required this.abschnittLabel,
    required this.fundstelle,
    required this.hinweis,
  });
}

List<SprachCheckTreffer> runSprachCheck(Map<String, String> abschnitte) {
  final ergebnisse = <SprachCheckTreffer>[];
  for (final a in gutachtenAbschnitte) {
    final text = abschnitte[a.key] ?? '';
    if (text.trim().isEmpty) continue;
    for (final regel in sprachRegeln) {
      for (final match in regel.pattern.allMatches(text)) {
        ergebnisse.add(SprachCheckTreffer(
          abschnittKey: a.key,
          abschnittLabel: a.label,
          fundstelle: match.group(0) ?? '',
          hinweis: regel.hinweis,
        ));
      }
    }
  }
  return ergebnisse;
}

/// ----------- Platzhalter-Ersetzung -----------

/// Katalog aller verfügbaren Platzhalter (für Picker in Anschreiben/Vorlagen).
const List<({String token, String alias, String label})>
    kAktenwerkPlatzhalterKatalog = [
  (token: '{{sache}}', alias: r'$Sache', label: 'Kurzrubrum / Sache (z. B. Müller ./. Schmidt)'),
  (token: '{{aktenzeichen}}', alias: r'$AZ', label: 'Eigenes Aktenzeichen'),
  (token: '{{gerichts_az}}', alias: r'$GerichtsAZ', label: 'Gerichts-Aktenzeichen'),
  (token: '{{azExtern}}', alias: r'$AufDatum', label: 'Externes AZ / Auftragsreferenz'),
  (token: '{{ihr_zeichen}}', alias: r'$IhrZeichen', label: 'Ihr Zeichen (des Empfängers / Beteiligten)'),
  (token: '{{auftraggeber}}', alias: r'$Auftraggeber', label: 'Name des Auftraggebers / Gerichts'),
  (token: '{{auftraggeberAnschrift}}', alias: r'$Anschrift', label: 'Anschrift des Auftraggebers'),
  (token: '{{gericht}}', alias: r'$Gericht', label: 'Gericht & Abteilung/Kammer'),
  (token: '{{richter}}', alias: r'$Richter', label: 'Richter:in / Sachbearbeiter:in'),
  (token: '{{klaeger}}', alias: r'$Klaeger', label: 'Kläger / Antragsteller'),
  (token: '{{beklagter}}', alias: r'$Beklagter', label: 'Beklagter / Antragsgegner'),
  (token: '{{objekt}}', alias: r'$Objekt', label: 'Objekt-Anschrift'),
  (token: '{{objektart}}', alias: r'$Objektart', label: 'Objektart & Baujahr'),
  (token: '{{ortstermin}}', alias: r'$Ortstermin', label: 'Datum des Ortstermins'),
  (token: '{{ortstermin_uhrzeit}}', alias: r'$OrtsterminUhrzeit', label: 'Uhrzeit des Ortstermins (von–bis)'),
  (token: '{{ortstermin_alt}}', alias: r'$OrtsterminAlt', label: 'Bisheriger Ortstermin (bei Umladung)'),
  (token: '{{frist}}', alias: r'$Frist', label: 'Frist zur Gutachtenerstattung'),
  (token: '{{beweisbeschluss1}}', alias: r'$Beweisbeschluss', label: 'Datum des Beweisbeschlusses'),
  (token: '{{streitwert}}', alias: r'$Streitwert', label: 'Streitwert / Gegenstandswert (€)'),
  (token: '{{vorschuss}}', alias: r'$Vorschuss', label: 'Angeforderter / gezahlter Kostenvorschuss (€)'),
  (token: '{{kostenlimit}}', alias: r'$Kostenlimit', label: 'Kostenlimit gem. § 8a JVEG (€)'),
  (token: '{{schadensnummer}}', alias: r'$Schadensnummer', label: 'Schadensnummer (Versicherung)'),
  (token: '{{versicherungsschein_nr}}', alias: r'$VersicherungsscheinNr', label: 'Versicherungsschein-Nr. (Police)'),
  (token: '{{schadenstag}}', alias: r'$Schadenstag', label: 'Schadenstag'),
  (token: '{{versicherungsnehmer}}', alias: r'$Versicherungsnehmer', label: 'Versicherungsnehmer (VN)'),
  (token: '{{beweisfragen}}', alias: r'$Beweisfragen', label: 'Alle nummerierten Beweisfragen der Akte'),
  (token: '{{geladene_beteiligte}}', alias: r'$GeladeneBeteiligte', label: 'Liste aller zum Ortstermin geladenen Beteiligten'),
  (token: '{{verteiler}}', alias: r'$Verteiler', label: 'Verteiler: alle Beteiligten mit Rolle (für Briefende)'),
  (token: '{{zf.Name}}', alias: r'$Name', label: 'Zusatzfelder der Akte (Platzhalter siehe Akte › Zusatzfelder)'),
  (token: '{{aktenbaende_rueckgabe}}', alias: r'$Aktenbaende', label: 'Aufstellung der Gerichtsakten-Bände (Seiten von–bis)'),
  (token: '{{heute}}', alias: r'$Heute', label: 'Heutiges Datum'),
];

/// Baut die vollständige Platzhalter-Map für Vorlagen, Gutachten und Anschreiben.
/// Unterstützt sowohl `{{platzhalter}}` als auch Gutachten-Manager-Syntax `$Variable`.
Map<String, String> buildAktenwerkPlatzhalter({
  AuftraegeData? auftrag,
  KundenData? kunde,
  String? ihrZeichenOverride,
  DateTime? heute,
}) {
  String kundeName() {
    if (kunde == null) return '';
    if ((kunde.firma ?? '').isNotEmpty) return kunde.firma!;
    return [kunde.vorname, kunde.nachname]
        .whereType<String>()
        .where((s) => s.isNotEmpty)
        .join(' ');
  }

  String kundeAnschrift() {
    if (kunde == null) return '';
    final zeilen = <String>[
      kundeName(),
      kunde.strasse ?? '',
      [kunde.plz, kunde.ort]
          .whereType<String>()
          .where((s) => s.isNotEmpty)
          .join(' '),
    ].where((s) => s.trim().isNotEmpty).toList();
    return zeilen.join(', ');
  }

  String objekt() {
    if (auftrag == null) return '';
    return [auftrag.objektStrasse, auftrag.objektPlz, auftrag.objektOrt]
        .whereType<String>()
        .where((s) => s.isNotEmpty)
        .join(', ');
  }

  String fmt(DateTime? d) {
    if (d == null) return '';
    return '${d.day.toString().padLeft(2, '0')}.${d.month.toString().padLeft(2, '0')}.${d.year}';
  }

  String fmtEuro(double? v) {
    if (v == null) return '';
    return '${v.toStringAsFixed(2).replaceAll('.', ',')} €';
  }

  final now = heute ?? DateTime.now();
  final gm = AuftragGmExtras.fromAuftragExtras(auftrag?.extras);
  final sache = auftrag == null ? '' : buildSacheKurzbezeichnung(auftrag);

  final uhrzeitVon = gm.ortsterminUhrzeitVon.trim();
  final uhrzeitBis = gm.ortsterminUhrzeitBis.trim();
  final uhrzeitStr = uhrzeitVon.isNotEmpty && uhrzeitBis.isNotEmpty
      ? '$uhrzeitVon bis ca. $uhrzeitBis Uhr'
      : (uhrzeitVon.isNotEmpty ? '$uhrzeitVon Uhr' : '');

  // Beweisfragen-Block
  final fragen = decodeBeweisfragen(auftrag?.beweisfragenJson);
  final beweisfragenStr = fragen.isEmpty
      ? ''
      : fragen.map((f) => '${f.nr}. ${f.frage}').join('\n\n');

  // Geladene Beteiligte
  final beteiligte = decodeBeteiligte(auftrag?.beteiligteJson)
      .where((b) => b.zumOrtsterminLaden && b.name.trim().isNotEmpty)
      .toList();
  final geladeneStr = beteiligte.isEmpty
      ? ''
      : beteiligte.map((b) {
          final vert =
              b.vertritt.trim().isNotEmpty ? ' (für ${b.vertritt.trim()})' : '';
          return '• ${b.rolle}$vert: ${b.name.trim()}';
        }).join('\n');

  // Verteiler: alle Beteiligten mit Rolle (GM-Platzhalter $Verteiler)
  final alleBeteiligten = decodeBeteiligte(auftrag?.beteiligteJson)
      .where((b) => b.name.trim().isNotEmpty)
      .toList();
  final verteilerStr = alleBeteiligten.map((b) {
    final vert =
        b.vertritt.trim().isNotEmpty ? ' (für ${b.vertritt.trim()})' : '';
    return '${b.rolle}$vert: ${b.name.trim()}';
  }).join('\n');

  // Aktenbände-Aufstellung
  final baendeStr = gm.aktenbaende.isEmpty
      ? ''
      : gm.aktenbaende.map((b) {
          final seiten =
              (b.seitenVon != null || b.seitenBis != null)
                  ? ' (Bl. ${b.seitenVon ?? 1}–${b.seitenBis ?? "?"})'
                  : '';
          return '• Band ${b.bandNr}: ${b.bezeichnung}$seiten';
        }).join('\n');

  final ihrZeichen = (ihrZeichenOverride ?? auftrag?.azExtern ?? '').trim();
  final gerichtsAz =
      (auftrag?.gerichtsAktenzeichen ?? auftrag?.azExtern ?? '').trim();

  return <String, String>{
    // Standard {{...}} Syntax
    '{{auftraggeber}}': kundeName(),
    '{{auftraggeberAnschrift}}': kundeAnschrift(),
    '{{objekt}}': objekt(),
    '{{objektart}}': auftrag?.objektart ?? '',
    '{{baujahr}}': auftrag?.baujahr ?? '',
    '{{ortstermin}}': fmt(auftrag?.ortsterminAm),
    '{{ortstermin_uhrzeit}}': uhrzeitStr,
    '{{ortstermin_alt}}': fmt(gm.ortsterminAltAm),
    '{{ortstermin_verlegt_grund}}': gm.ortsterminVerlegtGrund,
    '{{frist}}': fmt(auftrag?.fristAm),
    '{{betreff}}': auftrag?.betreff ?? '',
    '{{sache}}': sache,
    '{{aktenzeichen}}': auftrag?.aktenzeichen ?? '',
    '{{azExtern}}': auftrag?.azExtern ?? '',
    '{{gerichts_az}}': gerichtsAz,
    '{{ihr_zeichen}}': ihrZeichen,
    '{{gericht}}': [auftrag?.gericht, auftrag?.gerichtsort]
        .whereType<String>()
        .where((s) => s.trim().isNotEmpty)
        .join(', '),
    '{{richter}}': auftrag?.richter ?? '',
    '{{klaeger}}': auftrag?.klaeger ?? (gm.parteiA.isNotEmpty ? gm.parteiA : ''),
    '{{beklagter}}': auftrag?.beklagter ?? (gm.parteiB.isNotEmpty ? gm.parteiB : ''),
    '{{beweisbeschluss1}}': fmt(auftrag?.beweisbeschluss1),
    '{{streitwert}}': fmtEuro(gm.streitwert),
    '{{vorschuss}}': fmtEuro(auftrag?.kostenvorschuss),
    '{{kostenlimit}}': fmtEuro(auftrag?.kostenLimit),
    '{{schadensnummer}}': gm.schadensnummer,
    '{{versicherungsschein_nr}}': gm.versicherungsscheinNr,
    '{{schadenstag}}': fmt(gm.schadenstag),
    '{{schadensursache}}': gm.schadensursache,
    '{{versicherungsnehmer}}': gm.versicherungsnehmer,
    '{{anspruchsteller}}': gm.anspruchsteller,
    '{{schiedsvertrag_vom}}': fmt(gm.schiedsvertragVom),
    '{{obmann}}': gm.obmann,
    '{{partei_a}}': gm.parteiA,
    '{{partei_b}}': gm.parteiB,
    '{{beweisfragen}}': beweisfragenStr,
    '{{geladene_beteiligte}}': geladeneStr,
    '{{aktenbaende_rueckgabe}}': baendeStr,
    '{{heute}}': fmt(now),
    '{{verteiler}}': verteilerStr,

    // Gutachten-Manager $Variable-Syntax (längere Keys zuerst durch Map-Reihenfolge)
    r'$VersicherungsscheinNr': gm.versicherungsscheinNr,
    r'$Versicherungsnehmer': gm.versicherungsnehmer,
    r'$GeladeneBeteiligte': geladeneStr,
    r'$Verteiler': verteilerStr,
    r'$OrtsterminUhrzeit': uhrzeitStr,
    r'$OrtsterminAlt': fmt(gm.ortsterminAltAm),
    r'$Schadensnummer': gm.schadensnummer,
    r'$Beweisbeschluss': fmt(auftrag?.beweisbeschluss1),
    r'$Beweisfragen': beweisfragenStr,
    r'$Auftraggeber': kundeName(),
    r'$Aktenbaende': baendeStr,
    r'$Kostenlimit': fmtEuro(auftrag?.kostenLimit),
    r'$Schadenstag': fmt(gm.schadenstag),
    r'$GerichtsAZ': gerichtsAz,
    r'$IhrZeichen': ihrZeichen,
    r'$Ortstermin': fmt(auftrag?.ortsterminAm),
    r'$Streitwert': fmtEuro(gm.streitwert),
    r'$Anschrift': kundeAnschrift(),
    r'$Vorschuss': fmtEuro(auftrag?.kostenvorschuss),
    r'$AufDatum': fmt(auftrag?.beweisbeschluss1 ?? auftrag?.createdAt),
    r'$Objektart': auftrag?.objektart ?? '',
    r'$Beklagter': auftrag?.beklagter ?? (gm.parteiB.isNotEmpty ? gm.parteiB : ''),
    r'$Klaeger': auftrag?.klaeger ?? (gm.parteiA.isNotEmpty ? gm.parteiA : ''),
    r'$Gericht': auftrag?.gericht ?? '',
    r'$Richter': auftrag?.richter ?? '',
    r'$Objekt': objekt(),
    r'$Frist': fmt(auftrag?.fristAm),
    r'$Sache': sache,
    r'$Heute': fmt(now),
    r'$AZ': auftrag?.aktenzeichen ?? '',
    // Zusatzfelder der Akte ($Platzhalter / {{zf.Platzhalter}})
    ...zusatzfelderPlatzhalter(auftrag?.extras),
  };
}

/// Platzhalter-Keys nach Länge absteigend, damit z. B. `$Sachverhalt`
/// nicht durch `$Sache` angebrochen wird.
List<MapEntry<String, String>> _nachLaenge(Map<String, String> map) =>
    map.entries.toList()..sort((a, b) => b.key.length.compareTo(a.key.length));

String applyVorlagenPlatzhalter(
  String text, {
  AuftraegeData? auftrag,
  KundenData? kunde,
  String? ihrZeichenOverride,
}) {
  final map = buildAktenwerkPlatzhalter(
    auftrag: auftrag,
    kunde: kunde,
    ihrZeichenOverride: ihrZeichenOverride,
  );
  var out = text;
  for (final e in _nachLaenge(map)) {
    out = out.replaceAll(e.key, e.value);
  }
  return out;
}

/// Ersetzt `{{...}}`- und `$Variable`-Platzhalter direkt im Delta-JSON einer Quill-Vorlage.
/// Werte werden JSON-escape-sicher eingesetzt, damit die resultierende
/// Zeichenkette weiterhin gültiges JSON ist.
String applyVorlagenPlatzhalterImDelta(
  String deltaJson, {
  AuftraegeData? auftrag,
  KundenData? kunde,
  String? ihrZeichenOverride,
}) {
  final map = buildAktenwerkPlatzhalter(
    auftrag: auftrag,
    kunde: kunde,
    ihrZeichenOverride: ihrZeichenOverride,
  );
  String escape(String v) => v
      .replaceAll('\\', r'\\')
      .replaceAll('"', r'\"')
      .replaceAll('\n', r'\n')
      .replaceAll('\r', r'\r')
      .replaceAll('\t', r'\t');
  var out = deltaJson;
  for (final e in _nachLaenge(map)) {
    out = out.replaceAll(e.key, escape(e.value));
  }
  return out;
}

/// ----------- Persistence-Helpers -----------

/// Key-Liste als flaches Array für Legacy-Kompat.
List<String> get gutachtenAbschnittsKeys =>
    gutachtenAbschnitte.map((a) => a.key).toList();

class GutachtenWithAuftrag {
  final GutachtenData gutachten;
  final AuftraegeData? auftrag;
  final KundenData? kunde;
  const GutachtenWithAuftrag(this.gutachten, this.auftrag, [this.kunde]);
}

class GutachtenRepository {
  GutachtenRepository(this._db);
  final AppDatabase _db;

  Stream<List<GutachtenWithAuftrag>> watchAll({String query = ''}) {
    final q = _db.select(_db.gutachten).join([
      leftOuterJoin(_db.auftraege,
          _db.auftraege.id.equalsExp(_db.gutachten.auftragId)),
      leftOuterJoin(_db.kunden,
          _db.kunden.id.equalsExp(_db.auftraege.kundeId)),
    ]);
    if (query.trim().isNotEmpty) {
      final like = '%${query.trim().toLowerCase()}%';
      q.where(_db.gutachten.nummer.lower().like(like) |
          _db.gutachten.bezeichnung.lower().like(like) |
          _db.gutachten.titel.lower().like(like) |
          _db.auftraege.aktenzeichen.lower().like(like));
    }
    q.orderBy([
      OrderingTerm(
          expression: _db.gutachten.updatedAt, mode: OrderingMode.desc),
    ]);
    return q.watch().map((rows) => rows
        .map((r) => GutachtenWithAuftrag(
              r.readTable(_db.gutachten),
              r.readTableOrNull(_db.auftraege),
              r.readTableOrNull(_db.kunden),
            ))
        .toList());
  }

  Future<int> upsert(GutachtenCompanion entry) async {
    if (entry.id.present) {
      await (_db.update(_db.gutachten)
            ..where((t) => t.id.equals(entry.id.value)))
          .write(entry.copyWith(updatedAt: Value(DateTime.now())));
      return entry.id.value;
    }
    return _db.into(_db.gutachten).insert(entry);
  }

  Future<int> delete(int id) =>
      (_db.delete(_db.gutachten)..where((t) => t.id.equals(id))).go();
}

Map<String, String> abschnitteFromJson(String? json) {
  if (json == null || json.trim().isEmpty) return {};
  try {
    final parsed = jsonDecode(json);
    if (parsed is Map) {
      return parsed.map((k, v) => MapEntry(k.toString(), v?.toString() ?? ''));
    }
  } catch (_) {}
  return {};
}

String abschnitteToJson(Map<String, String> map) => jsonEncode(map);

/// Eine Anlage am Gutachten — Verweis auf ein Dokument aus der Akte.
/// Wird im Text als `[Anlage N — Titel]` referenziert und beim Druck
/// hinten ans PDF angehängt.
class GutachtenAnlage {
  const GutachtenAnlage({
    required this.nr,
    required this.dokumentId,
    required this.titel,
    this.kategorie,
    this.datum,
    this.seitenbereich,
    this.hinweisRot,
  });
  final int nr;
  final int dokumentId;
  final String titel;
  final String? kategorie;
  final DateTime? datum;

  /// Optionale Seitenauswahl für PDF-Anlagen (z. B. "1, 3-5"), damit nur die
  /// wesentlichen Seiten ins Gutachten-PDF übernommen werden.
  final String? seitenbereich;

  /// Optionaler roter Hinweis-/Norm-Balken oben auf den Anlagen-Seiten
  /// (z. B. "Beleg [Q6] · Auszug aus DIN EN ISO 1461:2022-12, Abschn. 6.1 & 6.3").
  final String? hinweisRot;

  Map<String, dynamic> toJson() => {
        'nr': nr,
        'dokumentId': dokumentId,
        'titel': titel,
        if (kategorie != null) 'kategorie': kategorie,
        if (datum != null) 'datum': datum!.toIso8601String(),
        if ((seitenbereich ?? '').trim().isNotEmpty)
          'seitenbereich': seitenbereich!.trim(),
        if ((hinweisRot ?? '').trim().isNotEmpty)
          'hinweisRot': hinweisRot!.trim(),
      };

  static GutachtenAnlage? fromJson(Map<String, dynamic> j) {
    final nr = j['nr'];
    final id = j['dokumentId'];
    final titel = j['titel'];
    if (nr is! int || id is! int || titel is! String) return null;
    final dat = j['datum'];
    return GutachtenAnlage(
      nr: nr,
      dokumentId: id,
      titel: titel,
      kategorie: j['kategorie']?.toString(),
      datum: dat is String ? DateTime.tryParse(dat) : null,
      seitenbereich: j['seitenbereich']?.toString(),
      hinweisRot: j['hinweisRot']?.toString(),
    );
  }
}

List<GutachtenAnlage> anlagenFromJson(String? json) {
  if (json == null || json.trim().isEmpty) return const [];
  try {
    final parsed = jsonDecode(json);
    if (parsed is! List) return const [];
    return parsed
        .whereType<Map>()
        .map((m) => GutachtenAnlage.fromJson(m.cast<String, dynamic>()))
        .whereType<GutachtenAnlage>()
        .toList()
      ..sort((a, b) => a.nr.compareTo(b.nr));
  } catch (_) {
    return const [];
  }
}

String anlagenToJson(List<GutachtenAnlage> anlagen) =>
    jsonEncode(anlagen.map((a) => a.toJson()).toList());

final gutachtenRepositoryProvider = Provider<GutachtenRepository>((ref) {
  return GutachtenRepository(ref.watch(appDatabaseProvider));
});

final gutachtenQueryProvider = StateProvider<String>((ref) => '');

final gutachtenListProvider =
    StreamProvider<List<GutachtenWithAuftrag>>((ref) {
  return ref
      .watch(gutachtenRepositoryProvider)
      .watchAll(query: ref.watch(gutachtenQueryProvider));
});

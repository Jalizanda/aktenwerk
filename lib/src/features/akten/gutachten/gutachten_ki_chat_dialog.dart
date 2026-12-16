import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/ai/gutachten_wizard_ki_service.dart';
import 'gutachten_repository.dart';

const _kAccent = Color(0xFFF25C1F);

class _ChatTurn {
  _ChatTurn({
    required this.rolle,
    required this.text,
    this.geaenderteKeys = const [],
    this.vorherSnapshot,
    this.vorherRichDeltas,
    this.fotoNamen = const [],
  });

  final String rolle; // 'user' | 'assistant'
  final String text;
  final List<String> geaenderteKeys;
  final Map<String, String>? vorherSnapshot;
  final Map<String, String>? vorherRichDeltas;
  final List<String> fotoNamen;
}

/// Öffnet den interaktiven KI-Überarbeitungs-Chat für einen Gutachtenentwurf
/// (sowohl im KI-Wizard als auch direkt im Gutachten-Editor nutzbar).
Future<void> showGutachtenKiChatDialog(
  BuildContext context, {
  required Map<String, String> Function() getAktuelleAbschnitte,
  required void Function(Map<String, String> geaenderteAbschnitte)
      onAbschnitteAktualisiert,
  Map<String, String> Function()? getRichDeltas,
  void Function(Map<String, String> restoredRichDeltas)? onRestoreRichDeltas,
  String? objektKontext,
}) {
  return showDialog<void>(
    context: context,
    useRootNavigator: true,
    builder: (_) => _GutachtenKiChatDialog(
      getAktuelleAbschnitte: getAktuelleAbschnitte,
      onAbschnitteAktualisiert: onAbschnitteAktualisiert,
      getRichDeltas: getRichDeltas,
      onRestoreRichDeltas: onRestoreRichDeltas,
      objektKontext: objektKontext,
    ),
  );
}

class _GutachtenKiChatDialog extends ConsumerStatefulWidget {
  const _GutachtenKiChatDialog({
    required this.getAktuelleAbschnitte,
    required this.onAbschnitteAktualisiert,
    this.getRichDeltas,
    this.onRestoreRichDeltas,
    this.objektKontext,
  });

  final Map<String, String> Function() getAktuelleAbschnitte;
  final void Function(Map<String, String> geaenderteAbschnitte)
      onAbschnitteAktualisiert;
  final Map<String, String> Function()? getRichDeltas;
  final void Function(Map<String, String> restoredRichDeltas)?
      onRestoreRichDeltas;
  final String? objektKontext;

  @override
  ConsumerState<_GutachtenKiChatDialog> createState() =>
      _GutachtenKiChatDialogState();
}

class _GutachtenKiChatDialogState
    extends ConsumerState<_GutachtenKiChatDialog> {
  final _inputCtrl = TextEditingController();
  final _scrollCtrl = ScrollController();
  final List<_ChatTurn> _turns = [];
  final List<KiWizardFileInput> _pendingFotos = [];
  bool _busy = false;
  String _statusText = '';

  static const _vorschlaege = [
    'Formuliere Abschnitt IV noch sachlicher und gerichtsfester',
    'Prüfe alle Normzitate auf exakte Ausgabedaten & Stichtagsprinzip',
    'Straffe die Antworten in Abschnitt V auf den Punkt',
    'Prüfe die Kostenschätzung auf Plausibilität und rechne Summen neu',
  ];

  @override
  void dispose() {
    _inputCtrl.dispose();
    _scrollCtrl.dispose();
    super.dispose();
  }

  String _labelForKey(String key) {
    for (final a in gutachtenAbschnitte) {
      if (a.key == key) return a.label;
    }
    return key;
  }

  Future<void> _pickFotos() async {
    final res = await FilePicker.platform.pickFiles(
      allowMultiple: true,
      withData: true,
      type: FileType.image,
    );
    if (!mounted || res == null || res.files.isEmpty) return;
    setState(() {
      for (final f in res.files) {
        final Uint8List? bytes = f.bytes;
        if (bytes == null || bytes.isEmpty) continue;
        final lower = f.name.toLowerCase();
        final mime = lower.endsWith('.png')
            ? 'image/png'
            : lower.endsWith('.webp')
                ? 'image/webp'
                : 'image/jpeg';
        _pendingFotos.add(KiWizardFileInput(
          filename: f.name,
          mimeType: mime,
          bytes: bytes,
          isPhoto: true,
          kategorie: 'Foto Bausituation',
        ));
      }
    });
  }

  void _scrollToBottom() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scrollCtrl.hasClients) {
        _scrollCtrl.animateTo(
          _scrollCtrl.position.maxScrollExtent,
          duration: const Duration(milliseconds: 220),
          curve: Curves.easeOut,
        );
      }
    });
  }

  Future<void> _send([String? preset]) async {
    final text = (preset ?? _inputCtrl.text).trim();
    if ((text.isEmpty && _pendingFotos.isEmpty) || _busy) return;

    final fotosToSend = List<KiWizardFileInput>.from(_pendingFotos);
    final anweisung = text.isNotEmpty
        ? text
        : 'Werte die angehängten Fotos der Bausituation fachtechnisch aus und ergänze die passenden Abschnitte im Gutachten.';

    final aktuelleAbschnitte = widget.getAktuelleAbschnitte();
    final historyForApi = _turns
        .map((t) => (rolle: t.rolle, text: t.text))
        .toList();

    setState(() {
      _turns.add(_ChatTurn(
        rolle: 'user',
        text: anweisung,
        fotoNamen: fotosToSend.map((f) => f.filename).toList(),
      ));
      if (preset == null) _inputCtrl.clear();
      _pendingFotos.clear();
      _busy = true;
      _statusText = 'KI analysiert deine Änderungsanweisung …';
    });
    _scrollToBottom();

    try {
      final result = await ueberarbeiteGutachtenPerChat(
        ref: ref,
        anweisung: anweisung,
        aktuelleAbschnitte: aktuelleAbschnitte,
        chatVerlauf: historyForApi,
        zusaetzlicheFotos: fotosToSend,
        objektKontext: widget.objektKontext,
        onStatus: (s) {
          if (mounted) setState(() => _statusText = s);
        },
      );

      if (!mounted) return;

      // Vorher-Snapshot der geänderten Abschnitte (inkl. Rich-Deltas) für 1-Klick-Undo merken
      final aktuelleRichDeltas = widget.getRichDeltas?.call() ?? const {};
      final vorher = <String, String>{};
      final vorherRich = <String, String>{};
      final betroffeneBildAbschnitte = <String>[];
      for (final key in result.geaenderteAbschnitte.keys) {
        vorher[key] = aktuelleAbschnitte[key] ?? '';
        final rd = aktuelleRichDeltas[key];
        if (rd != null && rd.isNotEmpty) {
          vorherRich[key] = rd;
          if (rd.contains('"image"')) {
            betroffeneBildAbschnitte.add(_labelForKey(key));
          }
        }
      }

      var uebernehmen = true;
      if (betroffeneBildAbschnitte.isNotEmpty) {
        uebernehmen = (await showDialog<bool>(
              context: context,
              useRootNavigator: true,
              builder: (ctx) => AlertDialog(
                title: const Text('Rich-Text / Bilder überschreiben?'),
                content: Text(
                  'Die folgenden Abschnitte enthalten Formatierungen oder eingebettete Bilder aus dem Rich-Text-Editor:\n\n'
                  '• ${betroffeneBildAbschnitte.join('\n• ')}\n\n'
                  'Wenn die KI-Änderung übernommen wird, werden diese Abschnitte als Klartext gespeichert '
                  '(du kannst die Änderung anschließend per „Rückgängig“ komplett inkl. Bildern wiederherstellen).',
                ),
                actions: [
                  TextButton(
                    onPressed: () => Navigator.of(ctx).pop(false),
                    child: const Text('Nicht überschreiben'),
                  ),
                  FilledButton(
                    onPressed: () => Navigator.of(ctx).pop(true),
                    child: const Text('Trotzdem übernehmen'),
                  ),
                ],
              ),
            )) ??
            false;
        if (!mounted) return;
      }

      if (uebernehmen && result.geaenderteAbschnitte.isNotEmpty) {
        widget.onAbschnitteAktualisiert(result.geaenderteAbschnitte);
      }

      setState(() {
        _turns.add(_ChatTurn(
          rolle: 'assistant',
          text: uebernehmen
              ? result.zusammenfassung
              : '${result.zusammenfassung}\n\n(Hinweis: Änderung wurde wegen eingebetteter Bilder nicht übernommen.)',
          geaenderteKeys:
              uebernehmen ? result.geaenderteAbschnitte.keys.toList() : const [],
          vorherSnapshot:
              uebernehmen && vorher.isNotEmpty ? vorher : null,
          vorherRichDeltas:
              uebernehmen && vorherRich.isNotEmpty ? vorherRich : null,
        ));
      });
      _scrollToBottom();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _turns.add(_ChatTurn(
          rolle: 'assistant',
          text: 'Fehler bei der Überarbeitung: $e',
        ));
      });
      _scrollToBottom();
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _statusText = '';
        });
      }
    }
  }

  void _undoTurn(_ChatTurn turn) {
    final snap = turn.vorherSnapshot;
    if (snap == null || snap.isEmpty) return;
    widget.onAbschnitteAktualisiert(snap);
    if (turn.vorherRichDeltas != null && turn.vorherRichDeltas!.isNotEmpty) {
      widget.onRestoreRichDeltas?.call(turn.vorherRichDeltas!);
    }
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          'Änderung rückgängig gemacht (${snap.keys.map(_labelForKey).join(', ')}).',
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Dialog(
      insetPadding: const EdgeInsets.all(20),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 780, maxHeight: 680),
        child: Column(
          children: [
            // Header
            Padding(
              padding: const EdgeInsets.fromLTRB(18, 14, 12, 10),
              child: Row(
                children: [
                  Container(
                    padding: const EdgeInsets.all(7),
                    decoration: BoxDecoration(
                      color: _kAccent.withValues(alpha: 0.12),
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: const Icon(Icons.auto_awesome,
                        color: _kAccent, size: 20),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'KI-Überarbeitung · Gutachten-Chat',
                          style: Theme.of(context)
                              .textTheme
                              .titleMedium
                              ?.copyWith(fontWeight: FontWeight.w700),
                        ),
                        Text(
                          'Gib Anweisungen zur Anpassung – die KI aktualisiert die passenden Gutachten-Felder direkt.',
                          style: Theme.of(context)
                              .textTheme
                              .bodySmall
                              ?.copyWith(color: cs.onSurfaceVariant),
                        ),
                      ],
                    ),
                  ),
                  IconButton(
                    icon: const Icon(Icons.close),
                    onPressed: () =>
                        Navigator.of(context, rootNavigator: true).pop(),
                  ),
                ],
              ),
            ),
            const Divider(height: 1),

            // Chat-Verlauf
            Expanded(
              child: _turns.isEmpty
                  ? SingleChildScrollView(
                      padding: const EdgeInsets.all(20),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            'Beispiele für Anweisungen:',
                            style: Theme.of(context)
                                .textTheme
                                .labelLarge
                                ?.copyWith(color: cs.onSurfaceVariant),
                          ),
                          const SizedBox(height: 10),
                          Wrap(
                            spacing: 8,
                            runSpacing: 8,
                            children: [
                              for (final v in _vorschlaege)
                                ActionChip(
                                  avatar: const Icon(Icons.bolt,
                                      size: 16, color: _kAccent),
                                  label: Text(v,
                                      style: const TextStyle(fontSize: 12.5)),
                                  onPressed: _busy ? null : () => _send(v),
                                ),
                            ],
                          ),
                          const SizedBox(height: 16),
                          Container(
                            padding: const EdgeInsets.all(12),
                            decoration: BoxDecoration(
                              color: cs.surfaceContainerHighest
                                  .withValues(alpha: 0.45),
                              borderRadius: BorderRadius.circular(10),
                            ),
                            child: const Text(
                              'Tipp: Du kannst gezielt einzelne Stellen ändern lassen (z. B. „Ändere bei Beweisfrage 2.1.2 den Lastansatz auf 1,0 kN/m“ oder „Erhöhe Position 3 in der Kostenschätzung auf 680 €/m“), zusätzliche Fotos der Bausituation anhängen oder Änderungen per Klick wieder rückgängig machen.',
                              style: TextStyle(fontSize: 12.5),
                            ),
                          ),
                        ],
                      ),
                    )
                  : ListView.builder(
                      controller: _scrollCtrl,
                      padding: const EdgeInsets.all(16),
                      itemCount: _turns.length + (_busy ? 1 : 0),
                      itemBuilder: (ctx, i) {
                        if (i == _turns.length) {
                          return Padding(
                            padding: const EdgeInsets.symmetric(vertical: 8),
                            child: Row(
                              children: [
                                const SizedBox(
                                  width: 16,
                                  height: 16,
                                  child: CircularProgressIndicator(
                                      strokeWidth: 2),
                                ),
                                const SizedBox(width: 10),
                                Expanded(
                                  child: Text(
                                    _statusText.isNotEmpty
                                        ? _statusText
                                        : 'KI überarbeitet Gutachten …',
                                    style: TextStyle(
                                      fontSize: 13,
                                      color: cs.onSurfaceVariant,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          );
                        }
                        final t = _turns[i];
                        final isUser = t.rolle == 'user';
                        return Align(
                          alignment: isUser
                              ? Alignment.centerRight
                              : Alignment.centerLeft,
                          child: Container(
                            margin: const EdgeInsets.only(bottom: 10),
                            padding: const EdgeInsets.all(12),
                            constraints: const BoxConstraints(maxWidth: 620),
                            decoration: BoxDecoration(
                              color: isUser
                                  ? _kAccent.withValues(alpha: 0.12)
                                  : cs.surfaceContainerHighest
                                      .withValues(alpha: 0.6),
                              borderRadius: BorderRadius.circular(12),
                              border: Border.all(
                                color: isUser
                                    ? _kAccent.withValues(alpha: 0.3)
                                    : cs.outlineVariant,
                              ),
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                if (t.fotoNamen.isNotEmpty) ...[
                                  Wrap(
                                    spacing: 6,
                                    runSpacing: 4,
                                    children: [
                                      for (final fn in t.fotoNamen)
                                        Chip(
                                          visualDensity: VisualDensity.compact,
                                          avatar: const Icon(Icons.photo,
                                              size: 14),
                                          label: Text(fn,
                                              style: const TextStyle(
                                                  fontSize: 11)),
                                        ),
                                    ],
                                  ),
                                  const SizedBox(height: 6),
                                ],
                                SelectableText(
                                  t.text,
                                  style: const TextStyle(
                                      fontSize: 13.5, height: 1.4),
                                ),
                                if (t.geaenderteKeys.isNotEmpty) ...[
                                  const SizedBox(height: 8),
                                  Wrap(
                                    spacing: 6,
                                    runSpacing: 6,
                                    crossAxisAlignment:
                                        WrapCrossAlignment.center,
                                    children: [
                                      for (final k in t.geaenderteKeys)
                                        Container(
                                          padding: const EdgeInsets.symmetric(
                                              horizontal: 8, vertical: 3),
                                          decoration: BoxDecoration(
                                            color: const Color(0xFFECFDF5),
                                            borderRadius:
                                                BorderRadius.circular(6),
                                            border: Border.all(
                                                color: const Color(0xFFA7F3D0)),
                                          ),
                                          child: Text(
                                            '✓ ${_labelForKey(k)}',
                                            style: const TextStyle(
                                              fontSize: 11.5,
                                              fontWeight: FontWeight.w600,
                                              color: Color(0xFF065F46),
                                            ),
                                          ),
                                        ),
                                      if (t.vorherSnapshot != null)
                                        TextButton.icon(
                                          style: TextButton.styleFrom(
                                            visualDensity:
                                                VisualDensity.compact,
                                            padding: const EdgeInsets.symmetric(
                                                horizontal: 8),
                                          ),
                                          icon: const Icon(Icons.undo, size: 15),
                                          label: const Text('Rückgängig',
                                              style: TextStyle(fontSize: 12)),
                                          onPressed: () => _undoTurn(t),
                                        ),
                                    ],
                                  ),
                                ],
                              ],
                            ),
                          ),
                        );
                      },
                    ),
            ),

            // Eingabezeile
            const Divider(height: 1),
            if (_pendingFotos.isNotEmpty)
              Padding(
                padding: const EdgeInsets.fromLTRB(14, 8, 14, 0),
                child: Wrap(
                  spacing: 6,
                  runSpacing: 4,
                  children: [
                    for (var idx = 0; idx < _pendingFotos.length; idx++)
                      InputChip(
                        avatar: const Icon(Icons.photo_camera, size: 15),
                        label: Text(_pendingFotos[idx].filename,
                            style: const TextStyle(fontSize: 11.5)),
                        onDeleted: () =>
                            setState(() => _pendingFotos.removeAt(idx)),
                      ),
                  ],
                ),
              ),
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 10, 14, 12),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  IconButton(
                    tooltip: 'Foto der Bausituation anhängen',
                    icon: const Icon(Icons.add_a_photo_outlined),
                    onPressed: _busy ? null : _pickFotos,
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: TextField(
                      controller: _inputCtrl,
                      minLines: 1,
                      maxLines: 4,
                      enabled: !_busy,
                      textInputAction: TextInputAction.send,
                      onSubmitted: (_) => _send(),
                      decoration: const InputDecoration(
                        hintText:
                            'Anweisung zur Anpassung des Gutachtens eingeben …',
                        border: OutlineInputBorder(),
                        isDense: true,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  FilledButton.icon(
                    onPressed: _busy ? null : () => _send(),
                    icon: const Icon(Icons.send, size: 16),
                    label: const Text('Anwenden'),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

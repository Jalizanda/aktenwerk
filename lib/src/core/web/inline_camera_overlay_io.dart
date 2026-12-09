import 'dart:typed_data';

import 'package:flutter/material.dart';

/// Ergebnis der kompakten Inline-Kamera.
class InlineCameraResult {
  const InlineCameraResult({
    this.bytes,
    this.name = 'Foto.jpg',
    this.useSystemFallback = false,
  });

  final Uint8List? bytes;
  final String name;

  /// `true`, wenn der Nutzer die System-Kamera wünscht oder `getUserMedia`
  /// nicht verfügbar / verweigert wurde.
  final bool useSystemFallback;
}

/// Auf nativen Plattformen nicht verwendet (hier greift direkt `ImagePicker`).
bool get inlineCameraSupported => false;

Future<InlineCameraResult?> showInlineWebCameraOverlay(
  BuildContext context,
) async {
  return const InlineCameraResult(useSystemFallback: true);
}

/// IO-Stub (iOS, Android, macOS, Linux, Windows). Alle Methoden sind
/// No-Ops oder geben „nicht unterstützt" zurück.
import 'dart:typed_data';

/// Repräsentiert eine per Browser-Drag-&-Drop abgelegte Datei.
class DroppedWebFile {
  const DroppedWebFile({
    required this.name,
    required this.bytes,
    required this.mimeType,
  });
  final String name;
  final Uint8List bytes;
  final String mimeType;
}

/// Registriert einen Browser-weiten Drag-&-Drop-Listener für Dateien.
/// Auf nativen Plattformen ein No-Op.
void Function() registerFileDropListener({
  void Function(bool isDragging)? onDragStateChanged,
  required void Function(List<DroppedWebFile> files) onFilesDropped,
}) {
  return () {};
}

/// Öffnet [url] in einem neuen Browser-Fenster (Web-only).
/// Auf nativen Plattformen ein No-Op — Aufrufer sollte vorher
/// `kIsWeb` prüfen oder einen Fallback anbieten.
void openInNewWindow(String url,
    {String name = '_blank', String features = ''}) {
  // Nicht unterstützt auf nativen Plattformen.
}

/// Schließt das aktuelle Browser-Fenster — auf nativen Plattformen
/// ein No-Op.
void closeWindow() {
  // No-op
}

/// Aktuelle Origin der App (z. B. `https://aktenwerk-app.web.app`).
/// Auf nativen Plattformen leer.
String get appOrigin => '';

/// Pingt einen Stream, der ausgelöst wird, wenn der Browser-Tab den
/// Fokus erhält. Auf nativen Plattformen leerer Stream.
Stream<void> get windowFocusStream => const Stream.empty();

/// Stream für Browser-`online`-Events. Auf nativen Plattformen leer.
Stream<void> get windowOnlineStream => const Stream.empty();

/// Stream für Browser-`offline`-Events. Auf nativen Plattformen leer.
Stream<void> get windowOfflineStream => const Stream.empty();

/// Liefert `true` wenn der Browser online ist. Auf nativen Plattformen
/// `true` (Annahme: das OS regelt Connectivity selbst).
bool get isBrowserOnline => true;

// ---------------- Notifications (Web-only) ----------------

/// Aktueller Status der Browser-Notification-Permission.
/// Werte: 'granted' | 'denied' | 'default' | 'unsupported'.
String get notificationPermission => 'unsupported';

/// `true`, wenn die Browser-Notification-API nutzbar ist.
bool get notificationSupported => false;

/// Fragt die Browser-Notification-Permission ab.
Future<bool> requestNotificationPermission() async => false;

/// Zeigt eine Browser-Notification an.
void showBrowserNotification(String title,
    {String? body, String? tag, bool requireInteraction = false}) {
  // No-op
}

// ---------------- Viewport & Virtual Keyboard (iOS / iPadOS) ----------------

/// Berechnet den Versatz (Bottom-Inset in CSS-Pixeln) der virtuellen Tastatur.
/// Auf nativen Plattformen 0.0 (wird von Flutter MediaQuery geregelt).
double get visualViewportKeyboardInset => 0.0;

/// Stream für Änderungen des VisualViewports. Auf nativen Plattformen leer.
Stream<double> get visualViewportKeyboardStream => const Stream.empty();

/// Setzt das Window-Scroll-Offset zurück (No-Op auf nativen Plattformen).
void resetWindowScroll() {}

/// Prüft, ob das Gerät ein iOS- oder iPadOS-Gerät ist.
bool get isIOSorIPad => false;

// ---------------- Bild-Komprimierung für Uploads (Native) ----------------

/// Ergebnis einer clientseitigen Bild-Komprimierung vor dem Upload.
class CompressedImageResult {
  const CompressedImageResult({
    required this.bytes,
    required this.mimeType,
  });

  final Uint8List bytes;
  final String mimeType;
}

/// Verkleinert und komprimiert ein Bild vor dem Upload.
/// Auf nativen Plattformen (iOS/Android/Desktop) übernimmt `image_picker`
/// bereits `maxWidth`/`imageQuality`; hier erfolgt ein sicherer Durchlauf.
Future<CompressedImageResult> compressImageForUpload(
  Uint8List bytes, {
  required String mimeType,
  int maxDimension = 1600,
  double quality = 0.82,
}) async {
  return CompressedImageResult(bytes: bytes, mimeType: mimeType);
}


/// Web-Implementation. Kapselt `package:web` + `dart:js_interop` so,
/// dass die rufende Stelle nichts davon mitbekommt.
import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:web/web.dart' as web;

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
/// Gibt eine Callback-Funktion zurück, mit der der Listener in `dispose()`
/// wieder entfernt wird.
void Function() registerFileDropListener({
  void Function(bool isDragging)? onDragStateChanged,
  required void Function(List<DroppedWebFile> files) onFilesDropped,
}) {
  var dragging = false;
  Timer? leaveTimer;

  void setDragging(bool value) {
    if (dragging == value) return;
    dragging = value;
    onDragStateChanged?.call(value);
  }

  final onDragOver = ((web.Event event) {
    event.preventDefault();
    event.stopPropagation();
    try {
      final dragEvent = event as web.DragEvent;
      if (dragEvent.dataTransfer != null) {
        dragEvent.dataTransfer!.dropEffect = 'copy';
      }
    } catch (_) {}
    setDragging(true);
    leaveTimer?.cancel();
    leaveTimer = Timer(const Duration(milliseconds: 180), () {
      setDragging(false);
    });
  }).toJS;

  final onDragLeave = ((web.Event event) {
    try {
      final dragEvent = event as web.DragEvent;
      if (dragEvent.clientX <= 0 ||
          dragEvent.clientY <= 0 ||
          dragEvent.clientX >= web.window.innerWidth ||
          dragEvent.clientY >= web.window.innerHeight) {
        leaveTimer?.cancel();
        setDragging(false);
      }
    } catch (_) {}
  }).toJS;

  final onDrop = ((web.Event event) {
    event.preventDefault();
    event.stopPropagation();
    leaveTimer?.cancel();
    setDragging(false);

    Future<void>(() async {
      try {
        final dragEvent = event as web.DragEvent;
        final fileList = dragEvent.dataTransfer?.files;
        if (fileList == null || fileList.length == 0) return;
        final dropped = <DroppedWebFile>[];
        for (var i = 0; i < fileList.length; i++) {
          final file = fileList.item(i);
          if (file == null) continue;
          final arrayBuffer = await file.arrayBuffer().toDart;
          final bytes = arrayBuffer.toDart.asUint8List();
          dropped.add(
            DroppedWebFile(
              name: file.name,
              bytes: bytes,
              mimeType: file.type,
            ),
          );
        }
        if (dropped.isNotEmpty) {
          onFilesDropped(dropped);
        }
      } catch (_) {}
    });
  }).toJS;

  web.window.addEventListener('dragover', onDragOver);
  web.window.addEventListener('dragleave', onDragLeave);
  web.window.addEventListener('drop', onDrop);

  return () {
    leaveTimer?.cancel();
    web.window.removeEventListener('dragover', onDragOver);
    web.window.removeEventListener('dragleave', onDragLeave);
    web.window.removeEventListener('drop', onDrop);
  };
}

void openInNewWindow(String url,
    {String name = '_blank', String features = ''}) {
  web.window.open(url, name, features);
}

/// Schließt das aktuelle Browser-Fenster — funktioniert nur, wenn das
/// Fenster per Skript (window.open) geöffnet wurde, sonst ignoriert
/// der Browser den Aufruf.
void closeWindow() {
  try {
    web.window.close();
  } catch (_) {
    // Browser blockt den Close-Aufruf, wenn das Fenster nicht per
    // Skript geöffnet wurde — dann passiert einfach nichts.
  }
}

String get appOrigin => web.window.location.origin;

Stream<void> get windowFocusStream =>
    web.EventStreamProviders.focusEvent.forTarget(web.window).map((_) {});

Stream<void> get windowOnlineStream =>
    web.EventStreamProviders.onlineEvent.forTarget(web.window).map((_) {});

Stream<void> get windowOfflineStream =>
    web.EventStreamProviders.offlineEvent.forTarget(web.window).map((_) {});

bool get isBrowserOnline => web.window.navigator.onLine;

String get notificationPermission {
  try {
    return web.Notification.permission.toString();
  } catch (_) {
    return 'unsupported';
  }
}

bool get notificationSupported {
  try {
    web.Notification.permission;
    return true;
  } catch (_) {
    return false;
  }
}

Future<bool> requestNotificationPermission() async {
  if (!notificationSupported) return false;
  final completer = Completer<String>();
  web.Notification.requestPermission(((String p) {
    if (!completer.isCompleted) completer.complete(p);
  }).toJS);
  final result = await completer.future
      .timeout(const Duration(seconds: 30), onTimeout: () => 'denied');
  return result == 'granted';
}

void showBrowserNotification(String title,
    {String? body, String? tag, bool requireInteraction = false}) {
  if (!notificationSupported) return;
  if (notificationPermission != 'granted') return;
  try {
    web.Notification(
      title,
      web.NotificationOptions(
        body: body ?? '',
        tag: tag ?? '',
        requireInteraction: requireInteraction,
      ),
    );
  } catch (_) {
    // ignore
  }
}

// ---------------- Viewport & Virtual Keyboard (iOS / iPadOS) ----------------

/// Berechnet den Versatz (Bottom-Inset in CSS-Pixeln), den die virtuelle
/// Software-Tastatur auf mobilen Web-Browsern (insb. Safari auf iOS / iPadOS)
/// erzeugt, indem der VisualViewport mit der Fensterhöhe verglichen wird.
/// Gibt 0.0 zurück, wenn die Differenz vernachlässigbar klein ist (< 60px).
double get visualViewportKeyboardInset {
  try {
    final vv = web.window.visualViewport;
    if (vv == null) return 0.0;
    final winH = web.window.innerHeight;
    final vvH = vv.height;
    final diff = winH - vvH;
    // Tastaturhöhe auf Mobilgeräten typischerweise 150px - 450px.
    // Schwellenwert 60px filtert URL-Leisten-Änderungen in Safari heraus.
    if (diff > 60 && diff < winH * 0.85) {
      return diff.toDouble();
    }
    return 0.0;
  } catch (_) {
    return 0.0;
  }
}

/// Stream für Änderungen des VisualViewports (z. B. Tastatur auf-/zugeklappt
/// auf iPadOS / iOS Safari). Lauscht sowohl auf `resize` als auch auf `scroll`,
/// da iOS Safari/PWA beim Einblenden der Tastatur häufig zuerst `scroll` feuert.
Stream<double> get visualViewportKeyboardStream {
  try {
    final vv = web.window.visualViewport;
    if (vv == null) return const Stream.empty();
    late StreamController<double> controller;
    StreamSubscription<web.Event>? resizeSub;
    StreamSubscription<web.Event>? scrollSub;

    void emit() {
      if (controller.isClosed) return;
      final inset = visualViewportKeyboardInset;
      // Falls iOS Safari das gesamte Layout-Viewport nach oben geschoben hat,
      // setzen wir das Scroll-Offset sanft zurück, sobald die Tastatur offen ist,
      // damit die Kopfzeile oben bleibt und die Eingabe über der Tastatur sitzt.
      if (inset > 0 && (vv.offsetTop > 1 || web.window.scrollY > 1)) {
        resetWindowScroll();
      }
      controller.add(inset);
    }

    controller = StreamController<double>.broadcast(
      onListen: () {
        resizeSub =
            web.EventStreamProviders.resizeEvent.forTarget(vv).listen((_) {
          emit();
        });
        scrollSub =
            web.EventStreamProviders.scrollEvent.forTarget(vv).listen((_) {
          emit();
        });
      },
      onCancel: () {
        resizeSub?.cancel();
        scrollSub?.cancel();
      },
    );
    return controller.stream;
  } catch (_) {
    return const Stream.empty();
  }
}

/// Setzt das Window-Scroll-Offset auf (0, 0) zurück. Verhindert, dass WebKit
/// bei Fokus auf ein Textfeld das gesamte Flutter-Canvas unerwünscht nach oben schiebt.
void resetWindowScroll() {
  try {
    web.window.scrollTo(0.toJS, 0);
  } catch (_) {}
}

/// Prüft, ob der Browser auf einem iOS- oder iPadOS-Gerät läuft.
/// Erkennt auch iPads ab iPadOS 13, die sich als Desktop-Safari (Macintosh)
/// ausgeben, aber Multi-Touch unterstützen.
bool get isIOSorIPad {
  try {
    final ua = web.window.navigator.userAgent;
    if (ua.contains('iPad') || ua.contains('iPhone') || ua.contains('iPod')) {
      return true;
    }
    if (ua.contains('Macintosh') && web.window.navigator.maxTouchPoints > 1) {
      return true;
    }
    return false;
  } catch (_) {
    return false;
  }
}

// ---------------- Bild-Komprimierung für Uploads (HTML5 Canvas) ----------------

/// Ergebnis einer clientseitigen Bild-Komprimierung vor dem Upload.
class CompressedImageResult {
  const CompressedImageResult({
    required this.bytes,
    required this.mimeType,
  });

  final Uint8List bytes;
  final String mimeType;
}

/// Verkleinert und komprimiert ein Bild (JPEG/PNG/WEBP/HEIC) hardwarebeschleunigt
/// über ein HTML5-Canvas auf maximal [maxDimension] px Kantenlänge (JPEG).
/// So bleiben Texte auf Arbeitsblättern/Dokumenten gestochen scharf, während
/// iPhone-Fotos von 4–8 MB auf ca. 200–350 KB schrumpfen.
Future<CompressedImageResult> compressImageForUpload(
  Uint8List bytes, {
  required String mimeType,
  int maxDimension = 1600,
  double quality = 0.82,
}) async {
  String? objectUrl;
  try {
    final blob = web.Blob(
      <JSAny>[bytes.toJS].toJS,
      web.BlobPropertyBag(type: mimeType),
    );
    objectUrl = web.URL.createObjectURL(blob);

    final img = web.HTMLImageElement();
    final loadCompleter = Completer<void>();
    img.onload = ((web.Event _) {
      if (!loadCompleter.isCompleted) loadCompleter.complete();
    }).toJS;
    img.onerror = ((web.Event _) {
      if (!loadCompleter.isCompleted) {
        loadCompleter.completeError(Exception('Image decode failed'));
      }
    }).toJS;
    img.src = objectUrl;

    await loadCompleter.future.timeout(const Duration(seconds: 15));

    final srcW = img.naturalWidth;
    final srcH = img.naturalHeight;
    if (srcW <= 0 || srcH <= 0) {
      return CompressedImageResult(bytes: bytes, mimeType: mimeType);
    }

    final longest = math.max(srcW, srcH);
    final scale = longest > maxDimension ? (maxDimension / longest) : 1.0;
    final targetW = math.max(1, (srcW * scale).round());
    final targetH = math.max(1, (srcH * scale).round());

    final canvas = web.HTMLCanvasElement()
      ..width = targetW
      ..height = targetH;
    final ctx = canvas.getContext('2d') as web.CanvasRenderingContext2D?;
    if (ctx == null) {
      return CompressedImageResult(bytes: bytes, mimeType: mimeType);
    }
    // Weißer Hintergrund für evtl. transparente PNGs
    ctx.fillStyle = '#FFFFFF'.toJS;
    ctx.fillRect(0, 0, targetW, targetH);
    ctx.drawImage(img, 0, 0, targetW, targetH);

    final dataUrl = canvas.toDataURL('image/jpeg', quality.toJS);
    final commaIdx = dataUrl.indexOf(',');
    if (commaIdx < 0) {
      return CompressedImageResult(bytes: bytes, mimeType: mimeType);
    }
    final compressed = base64Decode(dataUrl.substring(commaIdx + 1));
    if (compressed.isEmpty) {
      return CompressedImageResult(bytes: bytes, mimeType: mimeType);
    }
    // Komprimierte Version nutzen, wenn sie kleiner ist oder das Bild
    // skaliert / von HEIC/PNG in JPEG gewandelt wurde.
    if (compressed.length < bytes.length ||
        scale < 1.0 ||
        mimeType != 'image/jpeg') {
      return CompressedImageResult(bytes: compressed, mimeType: 'image/jpeg');
    }
    return CompressedImageResult(bytes: bytes, mimeType: mimeType);
  } catch (_) {
    return CompressedImageResult(bytes: bytes, mimeType: mimeType);
  } finally {
    if (objectUrl != null) {
      try {
        web.URL.revokeObjectURL(objectUrl);
      } catch (_) {}
    }
  }
}


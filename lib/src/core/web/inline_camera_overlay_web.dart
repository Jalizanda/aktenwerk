import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:typed_data';
import 'dart:ui_web' as ui_web;

import 'package:flutter/material.dart';
import 'package:web/web.dart' as web;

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

/// Prüft, ob der Browser `navigator.mediaDevices.getUserMedia` unterstützt
/// (funktioniert auf iPadOS/iOS Safari über HTTPS sowie Chrome/Safari Desktop).
bool get inlineCameraSupported {
  try {
    web.window.navigator.mediaDevices;
    return true;
  } catch (_) {
    return false;
  }
}

/// Öffnet eine schwebende, kompakte Live-Kamera (~20 % der Bildschirmfläche),
/// sodass die App (`chat.aktenwerk.app`) im Hintergrund vollständig sichtbar bleibt
/// und Apple nicht die Vollbild-Kamera-App öffnet.
Future<InlineCameraResult?> showInlineWebCameraOverlay(
  BuildContext context,
) async {
  if (!inlineCameraSupported) {
    return const InlineCameraResult(useSystemFallback: true);
  }
  return showGeneralDialog<InlineCameraResult>(
    context: context,
    barrierDismissible: true,
    barrierLabel: 'Kamera schließen',
    // Hintergrund der App bleibt vollständig sichtbar
    barrierColor: Colors.transparent,
    transitionDuration: const Duration(milliseconds: 160),
    pageBuilder: (ctx, _, _) => const _InlineCameraFloatingWindow(),
  );
}

class _InlineCameraFloatingWindow extends StatefulWidget {
  const _InlineCameraFloatingWindow();

  @override
  State<_InlineCameraFloatingWindow> createState() =>
      _InlineCameraFloatingWindowState();
}

class _InlineCameraFloatingWindowState
    extends State<_InlineCameraFloatingWindow> {
  static int _viewCounter = 0;

  late final String _viewType;
  late final web.HTMLVideoElement _videoElement;

  web.MediaStream? _stream;
  bool _loading = true;
  bool _capturing = false;
  String? _error;
  String _facingMode = 'environment'; // Rückkamera als Standard

  @override
  void initState() {
    super.initState();
    _viewCounter++;
    _viewType = 'aw-inline-camera-view-$_viewCounter';

    _videoElement = web.HTMLVideoElement()
      ..autoplay = true
      ..muted = true
      ..playsInline = true;
    // Kritisch für iPadOS / iOS Safari: verhindert Vollbild-Videoplayer!
    _videoElement.setAttribute('playsinline', 'true');
    _videoElement.setAttribute('webkit-playsinline', 'true');
    _videoElement.style
      ..width = '100%'
      ..height = '100%'
      ..objectFit = 'cover'
      ..backgroundColor = '#000000'
      ..display = 'block';

    ui_web.platformViewRegistry.registerViewFactory(
      _viewType,
      (int viewId) => _videoElement,
    );

    _startCamera();
  }

  @override
  void dispose() {
    _stopStream();
    super.dispose();
  }

  void _stopStream() {
    final s = _stream;
    if (s != null) {
      try {
        for (final track in s.getTracks().toDart) {
          track.stop();
        }
      } catch (_) {}
      _stream = null;
    }
    try {
      _videoElement.srcObject = null;
    } catch (_) {}
  }

  Future<void> _startCamera() async {
    _stopStream();
    if (mounted) {
      setState(() {
        _loading = true;
        _error = null;
      });
    }
    try {
      final constraints = <String, Object>{
        'video': {
          'facingMode': {'ideal': _facingMode},
          'width': {'ideal': 1920},
          'height': {'ideal': 1080},
        },
        'audio': false,
      }.jsify() as web.MediaStreamConstraints;

      final stream = await web.window.navigator.mediaDevices
          .getUserMedia(constraints)
          .toDart;
      if (!mounted) {
        for (final track in stream.getTracks().toDart) {
          track.stop();
        }
        return;
      }
      _stream = stream;
      _videoElement.srcObject = stream;
      try {
        await _videoElement.play().toDart;
      } catch (_) {}

      if (mounted) {
        setState(() => _loading = false);
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error =
            'Live-Kamera nicht freigegeben. Du kannst unten die System-Kamera öffnen.';
      });
    }
  }

  void _toggleCamera() {
    _facingMode = _facingMode == 'environment' ? 'user' : 'environment';
    _startCamera();
  }

  void _capturePhoto() {
    if (_capturing || _loading || _error != null) return;
    setState(() => _capturing = true);
    try {
      final rawW = _videoElement.videoWidth;
      final rawH = _videoElement.videoHeight;
      if (rawW <= 0 || rawH <= 0) {
        setState(() => _capturing = false);
        return;
      }
      var targetW = rawW;
      var targetH = rawH;
      const maxDim = 1920;
      if (targetW > maxDim) {
        targetH = (targetH * (maxDim / targetW)).round();
        targetW = maxDim;
      }

      final canvas = web.HTMLCanvasElement()
        ..width = targetW
        ..height = targetH;
      final ctx = canvas.getContext('2d') as web.CanvasRenderingContext2D?;
      if (ctx == null) {
        setState(() => _capturing = false);
        return;
      }
      ctx.drawImage(_videoElement, 0, 0, targetW, targetH);

      final dataUrl = canvas.toDataURL('image/jpeg', 0.85.toJS);
      final commaIdx = dataUrl.indexOf(',');
      if (commaIdx < 0) {
        setState(() => _capturing = false);
        return;
      }
      final bytes = base64Decode(dataUrl.substring(commaIdx + 1));
      final ts = DateTime.now().millisecondsSinceEpoch;

      _stopStream();
      if (mounted) {
        Navigator.of(context, rootNavigator: true).pop(
          InlineCameraResult(
            bytes: Uint8List.fromList(bytes),
            name: 'Foto_$ts.jpg',
          ),
        );
      }
    } catch (_) {
      if (mounted) setState(() => _capturing = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final screen = MediaQuery.sizeOf(context);
    // Ca. 18–22 % der Bildschirmfläche auf dem iPad, sodass der Chat im
    // Hintergrund vollständig sichtbar und ablesbar bleibt.
    final width = (screen.width * 0.40).clamp(270.0, 380.0);
    final height = (screen.height * 0.36).clamp(240.0, 340.0);

    return SafeArea(
      child: Align(
        alignment: Alignment.bottomRight,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 14, 14, 82),
          child: Material(
            elevation: 14,
            shadowColor: Colors.black38,
            borderRadius: BorderRadius.circular(16),
            clipBehavior: Clip.antiAlias,
            color: const Color(0xFF0F172A),
            child: SizedBox(
              width: width,
              height: height,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  // Kompakte Kopfzeile
                  Container(
                    height: 38,
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                    color: const Color(0xFF1E293B),
                    child: Row(
                      children: [
                        const Icon(
                          Icons.photo_camera_outlined,
                          size: 16,
                          color: Colors.white70,
                        ),
                        const SizedBox(width: 6),
                        const Expanded(
                          child: Text(
                            'Kompakt-Kamera',
                            style: TextStyle(
                              color: Colors.white,
                              fontSize: 12.5,
                              fontWeight: FontWeight.w600,
                            ),
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                        IconButton(
                          tooltip: 'Kamera wechseln',
                          visualDensity: VisualDensity.compact,
                          padding: EdgeInsets.zero,
                          constraints: const BoxConstraints.tightFor(
                            width: 30,
                            height: 30,
                          ),
                          icon: const Icon(
                            Icons.cameraswitch_outlined,
                            size: 17,
                            color: Colors.white70,
                          ),
                          onPressed: _toggleCamera,
                        ),
                        IconButton(
                          tooltip: 'System-Kamera öffnen',
                          visualDensity: VisualDensity.compact,
                          padding: EdgeInsets.zero,
                          constraints: const BoxConstraints.tightFor(
                            width: 30,
                            height: 30,
                          ),
                          icon: const Icon(
                            Icons.open_in_full,
                            size: 16,
                            color: Colors.white70,
                          ),
                          onPressed: () {
                            _stopStream();
                            Navigator.of(context, rootNavigator: true).pop(
                              const InlineCameraResult(useSystemFallback: true),
                            );
                          },
                        ),
                        IconButton(
                          tooltip: 'Schließen',
                          visualDensity: VisualDensity.compact,
                          padding: EdgeInsets.zero,
                          constraints: const BoxConstraints.tightFor(
                            width: 30,
                            height: 30,
                          ),
                          icon: const Icon(
                            Icons.close,
                            size: 18,
                            color: Colors.white,
                          ),
                          onPressed: () {
                            _stopStream();
                            Navigator.of(context, rootNavigator: true).pop();
                          },
                        ),
                      ],
                    ),
                  ),

                  // Live-Vorschau
                  Expanded(
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        HtmlElementView(viewType: _viewType),
                        if (_loading)
                          Container(
                            color: Colors.black54,
                            alignment: Alignment.center,
                            child: const SizedBox(
                              width: 24,
                              height: 24,
                              child: CircularProgressIndicator(
                                strokeWidth: 2.5,
                                color: Colors.white,
                              ),
                            ),
                          ),
                        if (_error != null)
                          Container(
                            color: const Color(0xFF0F172A),
                            padding: const EdgeInsets.all(14),
                            alignment: Alignment.center,
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                const Icon(
                                  Icons.videocam_off_outlined,
                                  color: Colors.white60,
                                  size: 28,
                                ),
                                const SizedBox(height: 8),
                                Text(
                                  _error!,
                                  textAlign: TextAlign.center,
                                  style: const TextStyle(
                                    color: Colors.white70,
                                    fontSize: 12,
                                  ),
                                ),
                                const SizedBox(height: 10),
                                FilledButton.icon(
                                  icon: const Icon(
                                    Icons.camera_alt_outlined,
                                    size: 16,
                                  ),
                                  label: const Text('System-Kamera'),
                                  onPressed: () {
                                    _stopStream();
                                    Navigator.of(
                                      context,
                                      rootNavigator: true,
                                    ).pop(
                                      const InlineCameraResult(
                                        useSystemFallback: true,
                                      ),
                                    );
                                  },
                                ),
                              ],
                            ),
                          ),
                      ],
                    ),
                  ),

                  // Auslöser-Leiste
                  Container(
                    height: 52,
                    color: const Color(0xFF1E293B),
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    child: Center(
                      child: FilledButton.icon(
                        style: FilledButton.styleFrom(
                          backgroundColor: const Color(0xFFEA580C),
                          foregroundColor: Colors.white,
                          padding: const EdgeInsets.symmetric(
                            horizontal: 18,
                            vertical: 8,
                          ),
                        ),
                        icon: _capturing
                            ? const SizedBox(
                                width: 14,
                                height: 14,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                  color: Colors.white,
                                ),
                              )
                            : const Icon(Icons.camera_alt, size: 18),
                        label: const Text('Foto aufnehmen'),
                        onPressed:
                            (_loading || _error != null || _capturing)
                                ? null
                                : _capturePhoto,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

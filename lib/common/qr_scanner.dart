import 'dart:async';
import 'dart:isolate';

import 'package:camera/camera.dart';
import 'package:fl_clash/common/qr_code.dart';
import 'package:fl_clash/plugins/app.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

/// The failures the page has to tell apart: a denied permission needs the
/// settings page, a missing camera is not worth a retry.
enum QrScannerErrorCode { permissionDenied, unsupported, unknown }

class QrScannerException implements Exception {
  const QrScannerException(this.errorCode, [this.message]);

  final QrScannerErrorCode errorCode;
  final String? message;

  @override
  String toString() =>
      'QrScannerException($errorCode${message == null ? '' : ': $message'})';
}

class QrScannerError {
  const QrScannerError(this.errorCode);

  final QrScannerErrorCode errorCode;
}

enum QrTorchState { unavailable, off, on }

class QrScannerState {
  const QrScannerState({
    this.isStarting = false,
    this.isRunning = false,
    this.torch = QrTorchState.unavailable,
    this.error,
  });

  final bool isStarting;
  final bool isRunning;
  final QrTorchState torch;
  final QrScannerError? error;

  QrScannerState copyWith({
    bool? isStarting,
    bool? isRunning,
    QrTorchState? torch,
    QrScannerError? error,
    bool clearError = false,
  }) {
    return QrScannerState(
      isStarting: isStarting ?? this.isStarting,
      isRunning: isRunning ?? this.isRunning,
      torch: torch ?? this.torch,
      error: clearError ? null : error ?? this.error,
    );
  }
}

/// The part of the scanner a test replaces. The camera plugin needs a device,
/// so everything the page talks to goes through this.
abstract class QrScannerEngine {
  Stream<QrCapture> get captures;

  Stream<QrTorchState> get torchStates;

  Future<void> start();

  Future<void> pause();

  Future<void> stop();

  Future<void> toggleTorch();

  Widget buildPreview();

  Future<void> dispose();
}

/// Frames are decoded off the main isolate, and no faster than this: a QR code
/// stays in view for far longer than a beat, and every extra frame only costs
/// battery.
const _frameGap = Duration(milliseconds: 120);

class CameraQrScannerEngine implements QrScannerEngine {
  final _captures = StreamController<QrCapture>.broadcast();
  final _torchStates = StreamController<QrTorchState>.broadcast();

  CameraController? _controller;
  var _torch = QrTorchState.unavailable;
  var _decoding = false;
  var _disposed = false;
  var _lastFrameAt = DateTime.fromMillisecondsSinceEpoch(0);

  @override
  Stream<QrCapture> get captures => _captures.stream;

  @override
  Stream<QrTorchState> get torchStates => _torchStates.stream;

  @override
  Future<void> start() async {
    if (_disposed) {
      return;
    }
    final existing = _controller;
    if (existing != null) {
      try {
        await existing.resumePreview();
        if (!existing.value.isStreamingImages) {
          await existing.startImageStream(_handleFrame);
        }
        return;
      } on CameraException catch (error) {
        await _release();
        throw _mapError(error);
      }
    }
    // CameraX lists no camera at all until the permission is granted, so the
    // permission is asked for before the list is read: otherwise a fresh
    // install looks like a device without a camera.
    if (defaultTargetPlatform == TargetPlatform.android) {
      final granted = await app?.requestCameraPermission();
      if (granted == false) {
        throw const QrScannerException(QrScannerErrorCode.permissionDenied);
      }
    }
    final List<CameraDescription> cameras;
    try {
      cameras = await availableCameras();
    } on CameraException catch (error) {
      throw _mapError(error);
    }
    if (cameras.isEmpty) {
      throw const QrScannerException(QrScannerErrorCode.unsupported);
    }
    final camera = cameras.firstWhere(
      (camera) => camera.lensDirection == CameraLensDirection.back,
      orElse: () => cameras.first,
    );
    final controller = CameraController(
      camera,
      ResolutionPreset.high,
      enableAudio: false,
      imageFormatGroup: ImageFormatGroup.yuv420,
    );
    _controller = controller;
    try {
      await controller.initialize();
      await controller.startImageStream(_handleFrame);
    } on CameraException catch (error) {
      _controller = null;
      unawaited(controller.dispose());
      throw _mapError(error);
    }
    _setTorch(QrTorchState.off);
  }

  /// Pausing keeps the last frame on screen, which is what the page shows
  /// while it leaves.
  @override
  Future<void> pause() async {
    final controller = _controller;
    if (controller == null || !controller.value.isInitialized) {
      return;
    }
    try {
      if (controller.value.isStreamingImages) {
        await controller.stopImageStream();
      }
      await controller.pausePreview();
    } on CameraException catch (_) {
      // A camera torn down by the system has nothing left to pause.
    }
  }

  @override
  Future<void> stop() => _release();

  @override
  Future<void> toggleTorch() async {
    final controller = _controller;
    if (controller == null || !controller.value.isInitialized) {
      throw const QrScannerException(QrScannerErrorCode.unsupported);
    }
    final on = _torch != QrTorchState.on;
    try {
      await controller.setFlashMode(on ? FlashMode.torch : FlashMode.off);
    } on CameraException catch (error) {
      _setTorch(QrTorchState.unavailable);
      throw _mapError(error);
    }
    _setTorch(on ? QrTorchState.on : QrTorchState.off);
  }

  @override
  Widget buildPreview() {
    final controller = _controller;
    if (controller == null || !controller.value.isInitialized) {
      return const SizedBox.shrink();
    }
    final previewSize = controller.value.previewSize;
    if (previewSize == null) {
      return CameraPreview(controller);
    }
    // The preview is reported landscape, the page is portrait, so the sides
    // are swapped before the cover fit crops what does not fit.
    return ClipRect(
      child: FittedBox(
        fit: BoxFit.cover,
        child: SizedBox(
          width: previewSize.height,
          height: previewSize.width,
          child: CameraPreview(controller),
        ),
      ),
    );
  }

  @override
  Future<void> dispose() async {
    if (_disposed) {
      return;
    }
    _disposed = true;
    await _release();
    await _captures.close();
    await _torchStates.close();
  }

  Future<void> _release() async {
    final controller = _controller;
    _controller = null;
    _setTorch(QrTorchState.unavailable);
    if (controller == null) {
      return;
    }
    try {
      if (controller.value.isStreamingImages) {
        await controller.stopImageStream();
      }
    } on CameraException catch (_) {
      // The stream goes away with the camera either way.
    }
    try {
      await controller.dispose();
    } on CameraException catch (_) {
      // Nothing left to release.
    }
  }

  void _handleFrame(CameraImage image) {
    if (_decoding || _captures.isClosed) {
      return;
    }
    final now = DateTime.now();
    if (now.difference(_lastFrameAt) < _frameGap) {
      return;
    }
    final luminance = _luminanceOf(image);
    if (luminance == null) {
      return;
    }
    _lastFrameAt = now;
    _decoding = true;
    unawaited(_decode(luminance.$1, luminance.$2, luminance.$3));
  }

  Future<void> _decode(Uint8List luminance, int width, int height) async {
    try {
      final barcodes = await Isolate.run(
        () => decodeQrLuminance(luminance, width, height),
      );
      if (barcodes.isNotEmpty && !_captures.isClosed) {
        _captures.add(QrCapture(barcodes: barcodes));
      }
    } catch (error, stack) {
      // A frame the isolate cannot read is a frame without a code.
      debugPrint('QR decode failed: $error\n$stack');
    } finally {
      _decoding = false;
    }
  }

  /// Only the luminance plane matters to a QR code, and the camera hands it
  /// over padded, so it is compacted before it leaves this isolate.
  (Uint8List, int, int)? _luminanceOf(CameraImage image) {
    final width = image.width;
    final height = image.height;
    if (width <= 0 || height <= 0 || image.planes.isEmpty) {
      return null;
    }
    final group = image.format.group;
    if (group == ImageFormatGroup.yuv420 || group == ImageFormatGroup.nv21) {
      final plane = image.planes.first;
      final rowLength = width * height;
      if (plane.bytes.length < rowLength) {
        return null;
      }
      if (plane.bytesPerRow == width) {
        return (
          Uint8List.fromList(plane.bytes.sublist(0, rowLength)),
          width,
          height,
        );
      }
      final compacted = Uint8List(rowLength);
      for (var row = 0; row < height; row++) {
        final start = row * plane.bytesPerRow;
        if (start + width > plane.bytes.length) {
          return null;
        }
        compacted.setRange(row * width, (row + 1) * width, plane.bytes, start);
      }
      return (compacted, width, height);
    }
    if (group == ImageFormatGroup.bgra8888) {
      final bytes = image.planes.first.bytes;
      final pixelStride = image.planes.first.bytesPerPixel ?? 4;
      if (bytes.length < width * height * pixelStride) {
        return null;
      }
      final compacted = Uint8List(width * height);
      for (var index = 0; index < compacted.length; index++) {
        final offset = index * pixelStride;
        final blue = bytes[offset];
        final green = bytes[offset + 1];
        final red = bytes[offset + 2];
        compacted[index] = ((red + (green << 1) + blue) ~/ 4).clamp(0, 255);
      }
      return (compacted, width, height);
    }
    return null;
  }

  void _setTorch(QrTorchState state) {
    _torch = state;
    if (!_torchStates.isClosed) {
      _torchStates.add(state);
    }
  }

  QrScannerException _mapError(CameraException error) {
    final code = error.code.toLowerCase();
    if (code.contains('denied') ||
        code.contains('permission') ||
        code.contains('restricted')) {
      return QrScannerException(
        QrScannerErrorCode.permissionDenied,
        error.description,
      );
    }
    if (code.contains('notfound') ||
        code.contains('unavailable') ||
        code.contains('unsupported')) {
      return QrScannerException(
        QrScannerErrorCode.unsupported,
        error.description,
      );
    }
    return QrScannerException(QrScannerErrorCode.unknown, error.description);
  }
}

class QrScannerController extends ValueNotifier<QrScannerState> {
  QrScannerController({QrScannerEngine? engine})
    : _engine = engine ?? createEngine(),
      super(const QrScannerState()) {
    _torchSubscription = _engine.torchStates.listen(_handleTorch);
  }

  /// The page builds its own controller, so a widget test swaps the engine
  /// here instead of needing a camera.
  static QrScannerEngine Function() createEngine = CameraQrScannerEngine.new;

  final QrScannerEngine _engine;

  StreamSubscription<QrTorchState>? _torchSubscription;

  Future<void>? _starting;

  Stream<QrCapture> get captures => _engine.captures;

  /// The page mounts the preview as a static child of its `Scaffold`, so this
  /// listens for itself: the engine has nothing to show until the camera is
  /// initialized, and nothing would rebuild otherwise.
  Widget buildPreview() => ValueListenableBuilder<QrScannerState>(
    valueListenable: this,
    builder: (context, state, _) => _engine.buildPreview(),
  );

  Future<void> start() async {
    if (value.isStarting || value.isRunning) {
      return;
    }
    final starting = _starting = _runStart();
    try {
      await starting;
    } finally {
      if (identical(_starting, starting)) {
        _starting = null;
      }
    }
  }

  Future<void> _runStart() async {
    value = value.copyWith(isStarting: true, clearError: true);
    try {
      await _engine.start();
      value = value.copyWith(isStarting: false, isRunning: true);
    } catch (error) {
      value = value.copyWith(
        isStarting: false,
        isRunning: false,
        error: QrScannerError(
          error is QrScannerException
              ? error.errorCode
              : QrScannerErrorCode.unknown,
        ),
      );
      throw error is QrScannerException
          ? error
          : QrScannerException(QrScannerErrorCode.unknown, '$error');
    }
  }

  Future<void> pause() async {
    if (!value.isRunning) {
      return;
    }
    value = value.copyWith(isRunning: false);
    await _engine.pause();
  }

  Future<void> stop() async {
    if (!value.isRunning && !value.isStarting) {
      return;
    }
    final starting = _starting;
    value = value.copyWith(isRunning: false, isStarting: false);
    // Releasing the camera while it is still initializing leaves the plugin
    // half-bound, so a stop that races a start waits for it first.
    if (starting != null) {
      try {
        await starting;
      } on QrScannerException catch (_) {
        return;
      }
    }
    try {
      await _engine.stop();
    } on QrScannerException catch (_) {
      // Stopping twice is not an error worth surfacing.
    }
  }

  Future<void> toggleTorch() async {
    if (!value.isRunning) {
      return;
    }
    await _engine.toggleTorch();
  }

  void _handleTorch(QrTorchState state) {
    if (value.torch != state) {
      value = value.copyWith(torch: state);
    }
  }

  @override
  void dispose() {
    unawaited(_torchSubscription?.cancel());
    _torchSubscription = null;
    unawaited(_engine.dispose());
    super.dispose();
  }
}

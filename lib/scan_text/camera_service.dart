import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:camera/camera.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:google_mlkit_text_recognition/google_mlkit_text_recognition.dart';

import '../photo_stamp.dart';

typedef ScanCandidateExtractor = String? Function(String recognizedText);

class CameraService with WidgetsBindingObserver {
  CameraService._();
  static final CameraService instance = CameraService._();

  List<CameraDescription> _cameras = [];

  CameraController? controller;

  bool _isProcessing = false;
  _ScanSession? _activeScan;
  Future<void>? _captureOperation;

  /// The screen currently showing the camera.
  Object? _owner;

  /// How long an unused camera is kept alive for an instant reopen.
  static const Duration _idleTimeout = Duration(minutes: 1);
  Timer? _idleTimer;

  /// Start, pause and stop run one at a time, in the order they were called.
  Future<void> _lifecycleQueue = Future<void>.value();

  Future<void> _enqueue(Future<void> Function() operation) {
    final result = _lifecycleQueue.then((_) => operation());
    _lifecycleQueue = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  static final RegExp _whitespacePattern = RegExp(r'\s+');

  final Map<TextRecognitionScript, TextRecognizer> _recognizers = {};

  TextRecognizer _getRecognizer(TextRecognitionScript script) {
    return _recognizers.putIfAbsent(
      script,
      () => TextRecognizer(script: script),
    );
  }

  bool _observingLifecycle = false;

  Future<void> initialize() async {
    _cameras = await availableCameras();
    if (!_observingLifecycle) {
      WidgetsBinding.instance.addObserver(this);
      _observingLifecycle = true;
    }
  }

  // The camera is kept alive between screen visits; release it when the app
  // leaves the foreground so it is not held in the background.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden) {
      unawaited(stopCamera());
    }
  }

  /// Pauses the preview but keeps the controller alive, so the next
  /// [startCamera] only has to resume it. Ignored when another screen has
  /// taken over the camera since [owner] started it.
  Future<void> pause(Object owner) => _enqueue(() async {
    if (!identical(_owner, owner)) return;
    _owner = null;
    await _captureOperation;
    await cancelScanning();
    await waitForCameraConfiguration();
    if (!cameraIsInitialized()) return;
    try {
      await controller!.pausePreview();
    } on CameraException catch (error) {
      debugPrint('Could not pause preview: ${error.description}');
    }
    // A screen may have reopened the camera while it was being paused.
    if (_owner == null) _startIdleTimer();
  });

  void _startIdleTimer() {
    _idleTimer?.cancel();
    _idleTimer = Timer(_idleTimeout, () {
      unawaited(
        _enqueue(() async {
          if (_owner == null) await _stopCamera();
        }),
      );
    });
  }

  Future<void>? _cameraConfiguration;

  Future<void> _configureCamera(CameraController cameraController) async {
    try {
      await cameraController.setFocusMode(FocusMode.auto);
      await cameraController.setExposureMode(ExposureMode.auto);
      await cameraController.setFocusPoint(const Offset(0.5, 0.5));
      await cameraController.setExposurePoint(const Offset(0.5, 0.5));
    } on CameraException catch (error) {
      debugPrint('Camera configuration error: ${error.description}');
    }
  }

  Future<void> waitForCameraConfiguration() async {
    final configuration = _cameraConfiguration;

    if (configuration != null) {
      await configuration;
    }
  }

  Future<void> startCamera(Object owner) {
    _owner = owner;
    _idleTimer?.cancel();
    return _enqueue(_startCamera);
  }

  /// Whether [owner] is still the screen using the camera.
  bool isOwnedBy(Object owner) => identical(_owner, owner);

  Future<void> _startCamera() async {
    if (cameraIsInitialized()) {
      try {
        // A screen that is still closing may have left a scan running.
        await cancelScanning();
        await controller!.resumePreview();
        return;
      } on CameraException catch (error) {
        debugPrint('Could not resume preview: ${error.description}');
        await _stopCamera();
      }
    }

    if (_cameras.isEmpty) {
      throw Exception('No cameras available');
    }

    final selectedCamera = _cameras.firstWhere(
      (camera) => camera.lensDirection == CameraLensDirection.back,
      orElse: () => _cameras.first,
    );

    final cameraController = CameraController(
      selectedCamera,
      ResolutionPreset.high,
      enableAudio: false,
      // ML Kit takes longer than one camera frame to process an image. A high
      // frame rate only creates frames that are dropped by [processingFrame].
      fps: 15,
      imageFormatGroup: Platform.isAndroid
          ? ImageFormatGroup.nv21
          : ImageFormatGroup.bgra8888,
    );

    try {
      await cameraController.initialize();
    } catch (_) {
      await cameraController.dispose();
      rethrow;
    }

    controller = cameraController;
    _cameraConfiguration = _configureCamera(cameraController);
  }

  Future<String?> scanImage({
    TextRecognitionScript script = TextRecognitionScript.latin,
    ScanCandidateExtractor? candidateExtractor,
    int requiredStableMatches = 2,
  }) async {
    if (cameraIsInitialized() == false) {
      throw Exception('Camera is not initialized');
    }

    if (_isProcessing) {
      throw Exception('Already processing an image');
    }

    _isProcessing = true;

    final session = _ScanSession();
    _activeScan = session;
    final recognizer = _getRecognizer(script);

    String? previousCandidate;
    int stableMatches = 0;

    try {
      await controller!.startImageStream((cameraImage) async {
        if (session.processingFrame ||
            session.textDetected ||
            session.cancelled) {
          return;
        }

        session.processingFrame = true;
        final frameFinished = Completer<void>();
        session.frameFinished = frameFinished;

        try {
          final inputImage = convertCameraImage(cameraImage);
          if (inputImage == null) return;

          final metadata = inputImage.metadata!;
          final rotation = metadata.rotation;
          final rawSize = metadata.size;

          final isSideways =
              rotation == InputImageRotation.rotation90deg ||
              rotation == InputImageRotation.rotation270deg;

          final imageSize = Platform.isAndroid && isSideways
              ? Size(rawSize.height, rawSize.width)
              : rawSize;

          final result = await recognizer.processImage(inputImage);

          if (session.cancelled) return;

          final scanArea = Rect.fromCenter(
            center: Offset(imageSize.width / 2, imageSize.height / 2),
            width: imageSize.width * 0.80,
            height: imageSize.height * 0.40,
          );

          final text = result.blocks
              .expand((block) => block.lines)
              .where((line) => scanArea.contains(line.boundingBox.center))
              .map((line) => line.text)
              .join('\n')
              .trim();

          final candidate = _extractCandidate(text, candidateExtractor);
          if (candidate == null) return;

          final candidateKey = candidate.toUpperCase();

          if (candidateKey == previousCandidate) {
            stableMatches++;
          } else {
            previousCandidate = candidateKey;
            stableMatches = 1;
          }

          if (stableMatches < requiredStableMatches) return;

          session.textDetected = true;
          await controller!.stopImageStream();

          if (!session.completer.isCompleted) {
            session.completer.complete(candidate);
          }
        } catch (error, stackTrace) {
          if (!session.cancelled && !session.completer.isCompleted) {
            session.completer.completeError(error, stackTrace);
          }
        } finally {
          session.processingFrame = false;
          frameFinished.complete();
        }
      });

      final detectedText = await session.completer.future;
      return detectedText?.trim();
    } finally {
      try {
        final frameFinished = session.frameFinished;
        if (frameFinished != null && !frameFinished.isCompleted) {
          await frameFinished.future;
        }

        if (controller?.value.isStreamingImages ?? false) {
          await controller!.stopImageStream();
        }
      } finally {
        if (identical(_activeScan, session)) {
          _activeScan = null;
        }
        _isProcessing = false;

        if (!session.finished.isCompleted) {
          session.finished.complete();
        }
      }
    }
  }

  Future<void> cancelScanning() async {
    final session = _activeScan;
    if (session == null) return;

    session.cancelled = true;
    if (!session.completer.isCompleted) {
      session.completer.complete(null);
    }
    await session.finished.future;
  }

  Future<String?> captureImage({
    TextRecognitionScript script = TextRecognitionScript.latin,
    ScanCandidateExtractor? candidateExtractor,
    Future<void> Function(Uint8List bytes)? onImageCaptured,
  }) {
    final operation = _captureImage(
      script: script,
      candidateExtractor: candidateExtractor,
      onImageCaptured: onImageCaptured,
    );
    // Tracked so [_stopCamera] never closes the controller or recognizers
    // while a capture is still using them.
    final tracked = operation.then<void>((_) {}, onError: (Object _) {});
    _captureOperation = tracked;
    tracked.whenComplete(() {
      if (identical(_captureOperation, tracked)) _captureOperation = null;
    });
    return operation;
  }

  Future<String?> _captureImage({
    required TextRecognitionScript script,
    ScanCandidateExtractor? candidateExtractor,
    Future<void> Function(Uint8List bytes)? onImageCaptured,
  }) async {
    await cancelScanning();
    await waitForCameraConfiguration();

    if (cameraIsInitialized() == false) {
      throw Exception('Camera is not initialized');
    }

    // No stamp on scan photos: it would be drawn into the text being read.
    await PhotoStamp.clear();
    final image = await controller!.takePicture();
    try {
      // The patched camera plugin returns the path while the file is still
      // being written in the background.
      await PhotoStamp.waitUntilWritten(image.path);
      final imageBytes = await image.readAsBytes();
      await onImageCaptured?.call(imageBytes);
      final codec = await ui.instantiateImageCodec(imageBytes);
      late final Size imageSize;
      try {
        final frame = await codec.getNextFrame();
        try {
          imageSize = Size(
            frame.image.width.toDouble(),
            frame.image.height.toDouble(),
          );
        } finally {
          frame.image.dispose();
        }
      } finally {
        codec.dispose();
      }

      final inputImage = InputImage.fromFilePath(image.path);
      final result = await _getRecognizer(script).processImage(inputImage);
      final scanArea = Rect.fromCenter(
        center: Offset(imageSize.width / 2, imageSize.height / 2),
        width: imageSize.width * 0.80,
        height: imageSize.height * 0.40,
      );
      final text = result.blocks
          .expand((block) => block.lines)
          .where((line) => scanArea.contains(line.boundingBox.center))
          .map((line) => line.text)
          .join('\n');
      return _extractCandidate(text, candidateExtractor);
    } finally {
      try {
        await File(image.path).delete();
      } on FileSystemException catch (error) {
        debugPrint('Could not delete temporary capture: $error');
      }
    }
  }

  String? _extractCandidate(
    String recognizedText,
    ScanCandidateExtractor? candidateExtractor,
  ) {
    final extracted = candidateExtractor == null
        ? recognizedText
        : candidateExtractor(recognizedText);

    if (extracted == null) return null;

    final candidate = extracted.replaceAll(_whitespacePattern, ' ').trim();
    return candidate.isEmpty ? null : candidate;
  }

  /// Fully releases the camera. Required before anything else opens one.
  Future<void> stopCamera() => _enqueue(_stopCamera);

  Future<void> _stopCamera() async {
    _idleTimer?.cancel();
    await _captureOperation;
    await cancelScanning();
    await waitForCameraConfiguration();
    _cameraConfiguration = null;

    // Cleared first so the UI never builds a preview of a disposed controller.
    final cameraController = controller;
    controller = null;
    if (cameraController?.value.isStreamingImages ?? false) {
      await cameraController!.stopImageStream();
    }
    await cameraController?.dispose();

    for (final recognizer in _recognizers.values) {
      await recognizer.close();
    }
    _recognizers.clear();
  }

  bool hasInitialize() {
    return _cameras.isNotEmpty;
  }

  bool cameraIsInitialized() {
    return controller != null && controller!.value.isInitialized;
  }

  static const Map<DeviceOrientation, int> _orientations = {
    DeviceOrientation.portraitUp: 0,
    DeviceOrientation.landscapeLeft: 90,
    DeviceOrientation.portraitDown: 180,
    DeviceOrientation.landscapeRight: 270,
  };

  InputImage? convertCameraImage(CameraImage image) {
    final currentController = controller;

    if (currentController == null || !currentController.value.isInitialized) {
      return null;
    }

    final camera = currentController.description;
    final sensorOrientation = camera.sensorOrientation;

    InputImageRotation? rotation;

    if (Platform.isIOS) {
      rotation = InputImageRotationValue.fromRawValue(sensorOrientation);
    } else if (Platform.isAndroid) {
      var rotationCompensation =
          _orientations[currentController.value.deviceOrientation];

      if (rotationCompensation == null) {
        return null;
      }

      if (camera.lensDirection == CameraLensDirection.front) {
        rotationCompensation = (sensorOrientation + rotationCompensation) % 360;
      } else {
        rotationCompensation =
            (sensorOrientation - rotationCompensation + 360) % 360;
      }

      rotation = InputImageRotationValue.fromRawValue(rotationCompensation);
    }

    if (rotation == null) {
      return null;
    }

    final format = InputImageFormatValue.fromRawValue(image.format.raw);

    if (format == null) {
      return null;
    }

    final isSupportedFormat = Platform.isAndroid
        ? format == InputImageFormat.nv21
        : format == InputImageFormat.bgra8888;

    if (!isSupportedFormat || image.planes.length != 1) {
      return null;
    }

    final plane = image.planes.first;

    return InputImage.fromBytes(
      bytes: plane.bytes,
      metadata: InputImageMetadata(
        size: Size(image.width.toDouble(), image.height.toDouble()),
        rotation: rotation,
        format: format,
        bytesPerRow: plane.bytesPerRow,
      ),
    );
  }
}

class _ScanSession {
  final Completer<String?> completer = Completer<String?>();
  final Completer<void> finished = Completer<void>();

  Completer<void>? frameFinished;
  bool processingFrame = false;
  bool textDetected = false;
  bool cancelled = false;
}

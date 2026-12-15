import 'dart:async';

import 'package:camera/camera.dart';
import 'package:flutter/widgets.dart';

/// Keeps the stamped-photo camera alive between screen visits, so reopening
/// the screen only has to resume the preview.
///
/// Only one camera can be open at a time: call [stop] before anything else
/// opens one.
class PhotoCamera with WidgetsBindingObserver {
  PhotoCamera._();
  static final PhotoCamera instance = PhotoCamera._();

  /// How long an unused camera is kept alive for an instant reopen.
  static const Duration _idleTimeout = Duration(minutes: 1);

  CameraController? _controller;
  Timer? _idleTimer;
  bool _observingLifecycle = false;

  /// The screen currently using the camera.
  Object? _owner;

  /// Start, pause and stop run one at a time, in the order they were called.
  Future<void> _queue = Future<void>.value();

  Future<T> _enqueue<T>(Future<T> Function() operation) {
    final result = _queue.then((_) => operation());
    _queue = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  /// The camera kept alive from an earlier visit, if any.
  CameraController? get current => _controller;

  Future<CameraController> start(Object owner) {
    _owner = owner;
    _idleTimer?.cancel();
    if (!_observingLifecycle) {
      WidgetsBinding.instance.addObserver(this);
      _observingLifecycle = true;
    }
    return _enqueue(_start);
  }

  Future<CameraController> _start() async {
    final existing = _controller;
    if (existing != null) {
      try {
        await existing.resumePreview();
        return existing;
      } on CameraException catch (e) {
        debugPrint('Could not resume preview: ${e.description}');
        await _stop();
      }
    }

    final cameras = await availableCameras();
    final back = cameras.firstWhere(
      (c) => c.lensDirection == CameraLensDirection.back,
      orElse: () => cameras.first,
    );
    // veryHigh (1080p) matches the 16:9 preview and is much faster to
    // capture and stamp than max (12MP).
    final controller = CameraController(
      back,
      ResolutionPreset.veryHigh,
      enableAudio: false,
    );
    try {
      await controller.initialize();
    } catch (_) {
      await controller.dispose();
      rethrow;
    }
    return _controller = controller;
  }

  /// Pauses the preview but keeps the camera alive for [_idleTimeout].
  /// Ignored when another screen has taken over since [owner] started it.
  Future<void> pause(Object owner) => _enqueue(() async {
    if (!identical(_owner, owner)) return;
    _owner = null;
    final controller = _controller;
    if (controller == null) return;
    try {
      await controller.pausePreview();
    } on CameraException catch (e) {
      debugPrint('Could not pause preview: ${e.description}');
    }
    // A screen may have reopened the camera while it was being paused.
    if (_owner == null) _startIdleTimer();
  });

  void _startIdleTimer() {
    _idleTimer?.cancel();
    _idleTimer = Timer(_idleTimeout, () {
      unawaited(
        _enqueue(() async {
          if (_owner == null) await _stop();
        }),
      );
    });
  }

  /// Fully releases the camera.
  Future<void> stop() => _enqueue(_stop);

  Future<void> _stop() async {
    _idleTimer?.cancel();
    final controller = _controller;
    _controller = null;
    await controller?.dispose();
  }

  // The camera must not be held while the app is in the background.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.hidden ||
        state == AppLifecycleState.paused) {
      unawaited(stop());
    }
  }
}

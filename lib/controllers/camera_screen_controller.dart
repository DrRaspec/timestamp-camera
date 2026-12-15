import 'dart:async';
import 'dart:io';

import 'package:camera/camera.dart';
import 'package:flutter/widgets.dart';
import 'package:get/get.dart';

import '../photo_camera.dart';
import '../photo_stamp.dart';

/// State for [CameraTestScreen]. Named to avoid clashing with the camera
/// package's own `CameraController`.
///
/// One instance per opened camera screen (registered with a unique tag), so a
/// closing screen can never dispose the camera of a newly opened one.
class CameraScreenController extends GetxController
    with WidgetsBindingObserver {
  static const String name = 'Luo Mao';

  final camera = Rxn<CameraController>();
  final error = RxnString();

  final busy = false.obs;

  /// Shots whose file is still being stamped and written in the background.
  final pending = <String>{}.obs;

  final shutterBlink = false.obs;

  /// JPEG quality in percent, chosen by the user. Lower gives smaller files.
  /// Applies from the next photo.
  final quality = PhotoStamp.defaultQuality.obs;
  final showGrid = false.obs;
  final flash = FlashMode.off.obs;
  final shots = <String>[].obs;
  final now = DateTime.now().obs;

  Timer? _clock;
  bool _initializing = false;
  bool _inBackground = false;
  bool _releasedWhileStarting = false;

  @override
  void onInit() {
    super.onInit();
    WidgetsBinding.instance.addObserver(this);
    _clock = Timer.periodic(const Duration(seconds: 1), (_) {
      final t = DateTime.now();
      if (t.minute != now.value.minute) now.value = t;
    });
    // A camera kept alive from an earlier visit is shown without a spinner.
    camera.value = PhotoCamera.instance.current;
    initCamera();
  }

  @override
  void onClose() {
    WidgetsBinding.instance.removeObserver(this);
    _clock?.cancel();
    PhotoCamera.instance.pause(this);
    // Stops stamping other screens' photos and frees the stamper's bitmap.
    PhotoStamp.clear().ignore();
    super.onClose();
  }

  // [PhotoCamera] releases the camera when the app leaves the foreground. It is
  // re-created on return, otherwise the preview freezes or goes black.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    switch (state) {
      case AppLifecycleState.hidden:
      case AppLifecycleState.paused:
        if (_inBackground) return;
        _inBackground = true;
        // Remove it from the UI so CameraPreview never builds with a disposed
        // controller.
        camera.value = null;
        _releasedWhileStarting = _initializing;
      case AppLifecycleState.resumed:
        if (!_inBackground) return;
        _inBackground = false;
        // Also retries after the user granted permission in Settings.
        if (camera.value == null) initCamera();
      default:
        break;
    }
  }

  Future<void> initCamera() async {
    if (_initializing || isClosed) return;
    _initializing = true;
    error.value = null;
    try {
      await _applyStamp();
      if (isClosed || _inBackground) return;

      final controller = await PhotoCamera.instance.start(this);
      if (isClosed || _releasedWhileStarting) return;
      await controller.setFlashMode(flash.value);

      // The screen closed or the app went to the background meanwhile.
      if (isClosed || _releasedWhileStarting) return;
      camera.value = controller;
    } catch (e) {
      // Closing or backgrounding releases the camera, so errors are expected.
      if (isClosed || _releasedWhileStarting) return;
      camera.value = null;
      await PhotoCamera.instance.stop();
      if (e is! CameraException) {
        error.value = e.toString();
      } else if (e.code.startsWith('CameraAccessDenied')) {
        error.value =
            'Camera permission denied.\nGrant it in Settings > Apps > this app > Permissions, then tap Retry.';
      } else {
        error.value = '${e.code}: ${e.description}';
      }
    } finally {
      _initializing = false;
      final restart = _releasedWhileStarting && !_inBackground;
      _releasedWhileStarting = false;
      // The app came back before this start had finished.
      if (restart) initCamera();
    }
  }

  Future<void> takePhoto() async {
    final controller = camera.value;
    if (controller == null ||
        !controller.value.isInitialized ||
        _initializing ||
        busy.value) {
      return;
    }
    busy.value = true;
    shutterBlink.value = true;
    Future.delayed(
      const Duration(milliseconds: 80),
      () => shutterBlink.value = false,
    );
    try {
      await _applyStamp();
      // Returns once the photo is captured. Stamping and writing the file go
      // on in the background, so the shutter is free for the next photo.
      final shot = await controller.takePicture();
      if (isClosed) return;
      pending.add(shot.path);
      shots.add(shot.path);
      _finishShot(shot.path);
    } catch (e) {
      if (!isClosed && camera.value != null) {
        Get.snackbar(
          'Capture failed',
          '$e',
          snackPosition: SnackPosition.BOTTOM,
        );
      }
    } finally {
      busy.value = false;
    }
  }

  /// Hands the native side the text and quality for the next photo. Called
  /// right before every shot so the time is current.
  Future<void> _applyStamp() => PhotoStamp.setText([
    name,
    formatStamp(DateTime.now()),
  ], quality: quality.value);

  void setQuality(int value) =>
      quality.value = value.clamp(PhotoStamp.minQuality, PhotoStamp.maxQuality);

  Future<void> _finishShot(String path) async {
    try {
      await PhotoStamp.waitUntilWritten(path);
      final bytes = await File(path).length();
      debugPrint('Photo size: ${(bytes / 1024).toStringAsFixed(1)} KB');
    } catch (e) {
      shots.remove(path);
      File(path).delete().ignore();
      if (!isClosed) {
        Get.snackbar(
          'Capture failed',
          '$e',
          snackPosition: SnackPosition.BOTTOM,
        );
      }
    } finally {
      pending.remove(path);
    }
  }

  Future<void> cycleFlash() async {
    final controller = camera.value;
    if (controller == null || _initializing || busy.value) return;
    final next = switch (flash.value) {
      FlashMode.off => FlashMode.auto,
      FlashMode.auto => FlashMode.always,
      _ => FlashMode.off,
    };
    try {
      await controller.setFlashMode(next);
      flash.value = next;
    } on CameraException catch (e) {
      Get.snackbar(
        'Flash not available',
        '${e.description}',
        snackPosition: SnackPosition.BOTTOM,
      );
    }
  }

  void toggleGrid() => showGrid.toggle();

  void deleteShot(int index) {
    if (pending.contains(shots[index])) return;
    final path = shots.removeAt(index);
    File(path).delete().ignore();
  }

  bool get canLeave => !busy.value && pending.isEmpty;

  void close() {
    if (canLeave) Get.back();
  }

  void done() {
    if (canLeave) Get.back(result: shots.toList());
  }
}

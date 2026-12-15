import 'dart:async';
import 'dart:ui' as ui;

import 'package:camera/camera.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:google_mlkit_text_recognition/google_mlkit_text_recognition.dart';
import 'package:permission_handler/permission_handler.dart';
import 'camera_service.dart';

/// Scans text live from the camera. If the live scan can't read it, the user
/// can take a photo and the text is read from that instead.
///
/// Pops with the accepted text, or null when closed without a result.
class CaptureTextScreen extends StatefulWidget {
  const CaptureTextScreen({
    super.key,
    this.scriptLanguage = TextRecognitionScript.latin,
    this.candidateExtractor,
    this.requiredStableMatches = 2,
  });

  final TextRecognitionScript scriptLanguage;

  /// Picks the wanted part out of the recognized text, or returns null to
  /// keep scanning. All text in the frame is used when omitted.
  final ScanCandidateExtractor? candidateExtractor;

  /// How many frames in a row must give the same text to accept it.
  final int requiredStableMatches;

  @override
  State<CaptureTextScreen> createState() => _CaptureTextScreenState();
}

class _CaptureTextScreenState extends State<CaptureTextScreen>
    with WidgetsBindingObserver {
  static const _scanDelay = Duration(milliseconds: 750);

  // A camera kept alive from an earlier visit is shown without a spinner.
  bool hasCameraPermission = CameraService.instance.cameraIsInitialized();
  late bool isInitializingCamera = !hasCameraPermission;
  bool _releasedInBackground = false;
  bool _isCapturing = false;
  bool _isScanning = false;
  Timer? _scanTimer;
  final _previewKey = GlobalKey();
  ui.Image? _frozenPreview;
  MemoryImage? _capturedImage;
  String? _cameraError;
  late Future<void> _initialization;
  Future<void>? _captureOperation;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _initialization = startCamera();
  }

  // The service releases the camera when the app is backgrounded; bring it
  // back when returning to this screen.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    switch (state) {
      case AppLifecycleState.hidden:
      case AppLifecycleState.paused:
        _releasedInBackground = true;
        _scanTimer?.cancel();
        setState(() => isInitializingCamera = true);
      case AppLifecycleState.resumed:
        if (!_releasedInBackground) return;
        _releasedInBackground = false;
        _initialization = _initialization.then((_) => startCamera());
      default:
        break;
    }
  }

  Future<void> startCamera() async {
    _cameraError = null;
    try {
      if (!CameraService.instance.cameraIsInitialized()) {
        final status = await Permission.camera.request();
        if (!mounted) return;
        hasCameraPermission = status == PermissionStatus.granted;
        if (!hasCameraPermission) return;
      }

      if (!CameraService.instance.hasInitialize()) {
        await CameraService.instance.initialize();
      }
      if (!mounted) return;
      await CameraService.instance.startCamera(this);
      // Show the preview as soon as the camera is initialized. Focus and
      // exposure configuration can finish while the user frames the text.
      _scheduleScan();
    } catch (error) {
      if (mounted) {
        _cameraError = 'Could not start the camera. Please reopen this screen.';
      }
      debugPrint('Camera error: $error');
    } finally {
      if (mounted) {
        setState(() => isInitializingCamera = false);
      }
    }
  }

  void _scheduleScan() {
    _scanTimer?.cancel();
    if (!mounted) return;
    _scanTimer = Timer(_scanDelay, () => unawaited(_scan()));
  }

  /// False while a dialog is open or the screen is closing.
  bool get _isOnTop => mounted && (ModalRoute.of(context)?.isCurrent ?? true);

  bool get _canScan =>
      _isOnTop &&
      !_isCapturing &&
      !_releasedInBackground &&
      CameraService.instance.isOwnedBy(this) &&
      CameraService.instance.cameraIsInitialized();

  Future<void> _scan() async {
    if (_isScanning || !_canScan) return;
    _isScanning = true;
    String? text;
    var failed = false;
    try {
      await CameraService.instance.waitForCameraConfiguration();
      if (!_canScan) return;
      text = await CameraService.instance.scanImage(
        script: widget.scriptLanguage,
        candidateExtractor: widget.candidateExtractor,
        requiredStableMatches: widget.requiredStableMatches,
      );
    } catch (error) {
      debugPrint('Scan error: $error');
      failed = true;
    } finally {
      _isScanning = false;
    }

    // A null text means the scan was cancelled, so it is not restarted here.
    if (!_canScan) return;
    if (failed) {
      _scheduleScan();
    } else if (text != null) {
      await _showResult(text);
      _scheduleScan();
    }
  }

  /// Closes the screen with [text] if the user accepts it.
  Future<void> _showResult(String? text) async {
    final hasText = text != null && text.isNotEmpty;
    final accepted = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(hasText ? 'Detected Text' : 'No Text Detected'),
        content: SingleChildScrollView(
          child: Text(hasText ? text : 'No text was detected in the image.'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('Scan again'),
          ),
          if (hasText)
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: const Text('OK'),
            ),
        ],
      ),
    );
    if (!mounted || accepted != true || !_isOnTop) return;
    Navigator.of(context).pop<String>(text);
  }

  Future<void> captureImage() async {
    if (!mounted || _isCapturing) return;
    _scanTimer?.cancel();
    setState(() => _isCapturing = true);
    ui.Image? frozenPreview;
    try {
      // The preview may still be resuming right after the screen opens.
      await _initialization;
      await CameraService.instance.cancelScanning();
      await WidgetsBinding.instance.endOfFrame;
      if (!mounted) return;
      final boundary =
          _previewKey.currentContext!.findRenderObject()
              as RenderRepaintBoundary;
      frozenPreview = await boundary.toImage();
      if (!mounted) return;
      setState(() => _frozenPreview = frozenPreview);
      // Cover the native texture before pausing can detach its surface.
      await WidgetsBinding.instance.endOfFrame;
      if (!mounted) return;
      await CameraService.instance.controller?.pausePreview();
      if (!mounted) return;
      final detectedText = await CameraService.instance.captureImage(
        script: widget.scriptLanguage,
        candidateExtractor: widget.candidateExtractor,
        onImageCaptured: (bytes) async {
          if (!mounted) return;
          final photo = MemoryImage(bytes);
          await precacheImage(photo, context);
          if (!mounted) return;
          setState(() => _capturedImage = photo);
          // Paint the captured photo before starting text recognition.
          if (mounted) await WidgetsBinding.instance.endOfFrame;
        },
      );
      if (!_isOnTop) return;
      await _showResult(detectedText);
    } catch (error) {
      debugPrint('Capture error: $error');
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Could not capture the image. Try again.'),
          ),
        );
      }
    } finally {
      if (mounted) {
        try {
          await CameraService.instance.controller?.resumePreview();
          // Keep the still image covering the texture while preview reattaches.
          if (mounted) await WidgetsBinding.instance.endOfFrame;
        } catch (error) {
          debugPrint('Could not resume camera preview: $error');
          if (mounted) {
            setState(
              () => _cameraError =
                  'Could not resume the camera. Please reopen this screen.',
            );
          }
        } finally {
          if (mounted) {
            setState(() {
              _capturedImage = null;
              _frozenPreview = null;
              _isCapturing = false;
            });
            _scheduleScan();
          }
        }
      }
      if (mounted) await WidgetsBinding.instance.endOfFrame;
      frozenPreview?.dispose();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _scanTimer?.cancel();
    unawaited(pauseCamera());
    super.dispose();
  }

  Future<void> pauseCamera() async {
    // Let initialization and any capture finish, then keep the camera alive
    // with a paused preview so reopening the screen is instant.
    await _initialization;
    await _captureOperation;
    await CameraService.instance.pause(this);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: SafeArea(
        child: isInitializingCamera
            ? const Center(child: CircularProgressIndicator())
            : _cameraError != null
            ? Center(child: Text(_cameraError!))
            : hasCameraPermission
            ? CameraService.instance.controller != null &&
                      CameraService.instance.controller!.value.isInitialized
                  ? Stack(
                      children: [
                        RepaintBoundary(
                          key: _previewKey,
                          child: ColoredBox(
                            color: Colors.black,
                            child: Center(
                              child: CameraPreview(
                                CameraService.instance.controller!,
                                child: Center(
                                  child: FractionallySizedBox(
                                    widthFactor: 0.80,
                                    heightFactor: 0.40,
                                    child: Container(
                                      decoration: BoxDecoration(
                                        border: Border.all(
                                          color: Colors.green,
                                          width: 3,
                                        ),
                                        borderRadius: BorderRadius.circular(12),
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                        if (_frozenPreview != null)
                          Positioned.fill(
                            child: RawImage(
                              image: _frozenPreview,
                              fit: BoxFit.contain,
                            ),
                          ),
                        if (_capturedImage != null)
                          Positioned.fill(
                            child: ColoredBox(
                              color: Colors.black,
                              child: Image(
                                image: _capturedImage!,
                                fit: BoxFit.contain,
                                gaplessPlayback: true,
                              ),
                            ),
                          ),
                        Positioned(
                          bottom: 20,
                          left: 0,
                          right: 0,
                          child: Center(
                            child: FloatingActionButton.large(
                              onPressed: _isCapturing
                                  ? null
                                  : () {
                                      _captureOperation = captureImage();
                                    },
                              tooltip: 'Take a photo and read its text',
                              child: _isCapturing
                                  ? const SizedBox.square(
                                      dimension: 28,
                                      child: CircularProgressIndicator(
                                        strokeWidth: 3,
                                      ),
                                    )
                                  : const Icon(Icons.camera_alt_outlined),
                            ),
                          ),
                        ),
                      ],
                    )
                  : const Center(child: CircularProgressIndicator())
            : const Center(child: Text('Camera permission denied')),
      ),
    );
  }
}

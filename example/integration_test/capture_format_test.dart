import 'dart:async';
import 'dart:io';

import 'package:camera_desktop/camera_desktop.dart';
import 'package:camera_platform_interface/camera_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

/// macOS: resolution presets keep their 2.0.0 sizes, `MediaSettings.fps`
/// sets the camera's frame rate (falling back to a supported one), explicit
/// format requests (`setCaptureFormatRequest`) capture in exactly the format
/// asked for, and luma-only, full-range yuv420 image streams. Runs on every
/// connected camera.
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  final plugin = CameraPlatform.instance as CameraDesktopPlugin;

  /// The connected cameras to test, optionally limited by
  /// `--dart-define=CAMERA_DESKTOP_TEST_CAMERAS=<name>,<name>`: only cameras
  /// whose names contain one of them (to leave out, for instance, a phone
  /// used as Continuity Camera).
  Future<List<CameraDescription>> cameras() async {
    if (!Platform.isMacOS) return const [];
    const only = String.fromEnvironment('CAMERA_DESKTOP_TEST_CAMERAS');
    final names = only
        .split(',')
        .map((n) => n.trim())
        .where((n) => n.isNotEmpty);
    final all = await plugin.availableCameras();
    if (names.isEmpty) return all;
    return [
      for (final c in all)
        if (names.any(c.name.contains)) c,
    ];
  }

  /// Streams [cameraId] for [seconds] after a 1.5 s warm-up (some cameras,
  /// such as an iPhone as Continuity Camera, take a moment to change their
  /// frame rate) and returns the frames per second delivered, and the last
  /// frame.
  Future<(double, CameraImageData)> measure(
    int cameraId, {
    double seconds = 3,
  }) async {
    final warmUp = Stopwatch();
    final watch = Stopwatch();
    var counted = 0;
    CameraImageData? last;
    final done = Completer<void>();
    final sub = plugin.onStreamedFrameAvailable(cameraId).listen((frame) {
      last = frame;
      if (!warmUp.isRunning && !watch.isRunning) warmUp.start();
      if (warmUp.isRunning && warmUp.elapsedMilliseconds >= 1500) {
        warmUp.stop();
        watch.start();
        return;
      }
      if (watch.isRunning) counted++;
      if (watch.elapsedMicroseconds > seconds * 1e6 && !done.isCompleted) {
        done.complete();
      }
    });
    try {
      await done.future.timeout(Duration(seconds: (seconds + 30).round()));
    } finally {
      await sub.cancel();
    }
    return (counted / (watch.elapsedMicroseconds / 1e6), last!);
  }

  testWidgets('presets deliver their 2.0.0 sizes', (tester) async {
    final all = await cameras();
    if (all.isEmpty) {
      markTestSkipped('No camera (or not macOS).');
      return;
    }
    const sizes = {
      ResolutionPreset.medium: (640, 480),
      ResolutionPreset.high: (1280, 720),
      ResolutionPreset.veryHigh: (1280, 720),
      ResolutionPreset.ultraHigh: (1920, 1080),
      ResolutionPreset.max: (1920, 1080),
    };
    for (final camera in all) {
      for (final MapEntry(key: preset, value: size) in sizes.entries) {
        final cameraId = await plugin.createCameraWithSettings(
          camera,
          MediaSettings(resolutionPreset: preset),
        );
        try {
          await plugin.initializeCamera(cameraId);
          final format = plugin.captureFormat(cameraId)!;
          // ignore: avoid_print
          print('[capture-format] ${camera.name} ${preset.name}: $format');
          expect((format.outputWidth, format.outputHeight), size);
          expect(format.outputPixelFormat, 'BGRA');
        } finally {
          await plugin.dispose(cameraId);
        }
      }
    }
  }, timeout: const Timeout(Duration(minutes: 3)));

  for (final useFfi in [true, false]) {
    final path = useFfi ? 'FFI' : 'MethodChannel fallback';
    testWidgets('luma-only, full-range yuv420 frames ($path)', (tester) async {
      final all = await cameras();
      if (all.isEmpty) {
        markTestSkipped('No camera (or not macOS).');
        return;
      }
      final defaultFactory = plugin.imageStreamPollerFactory;
      plugin.imageStreamPollerFactory = (handle) =>
          useFfi ? defaultFactory(handle) : null;
      plugin
        ..yuv420FullRange = true
        ..yuv420LumaOnly = true;
      addTearDown(() {
        plugin
          ..imageStreamPollerFactory = defaultFactory
          ..yuv420FullRange = false
          ..yuv420LumaOnly = false;
      });

      final cameraId = await plugin.createCameraWithSettings(
        all.first,
        const MediaSettings(resolutionPreset: ResolutionPreset.high),
      );
      try {
        await plugin.initializeCamera(
          cameraId,
          imageFormatGroup: ImageFormatGroup.yuv420,
        );
        final format = plugin.captureFormat(cameraId)!;
        expect(format.outputPixelFormat, '420f');
        expect(format.lumaOnly, isTrue);

        final (fps, frame) = await measure(cameraId, seconds: 1);
        expect(frame.format.group, ImageFormatGroup.yuv420);
        expect(frame.format.raw, 875704422);
        expect(frame.planes, hasLength(1));
        final y = frame.planes.single;
        expect((y.width, y.height), (frame.width, frame.height));
        expect(y.bytesPerPixel, 1);
        expect(y.bytes.length, y.bytesPerRow * frame.height);
        expect(
          (frame.width, frame.height),
          (format.outputWidth, format.outputHeight),
        );
        var min = 255, max = 0;
        for (var row = 0; row < frame.height; row++) {
          for (var x = 0; x < frame.width; x++) {
            final v = y.bytes[row * y.bytesPerRow + x];
            if (v < min) min = v;
            if (v > max) max = v;
          }
        }
        // ignore: avoid_print
        print(
          '[capture-format] luma only ($path): ${frame.width}x${frame.height}, '
          '${fps.toStringAsFixed(1)} fps, luma range [$min, $max]',
        );
        expect(max, greaterThan(min));
      } finally {
        await plugin.dispose(cameraId);
      }
    }, timeout: const Timeout(Duration(minutes: 2)));
  }

  /// The rate the plugin is expected to choose for [requested] in [format]:
  /// the requested one when supported, else the highest below it, else the
  /// lowest.
  double expectedRate(CameraDesktopDeviceFormat format, double requested) {
    if (format.supportsFrameRate(requested)) return requested;
    final below = format.frameRateRanges.where((r) => r.max < requested);
    if (below.isNotEmpty) {
      return below.map((r) => r.max).reduce((a, b) => a > b ? a : b);
    }
    return format.frameRateRanges
        .map((r) => r.min)
        .reduce((a, b) => a < b ? a : b);
  }

  testWidgets('MediaSettings.fps sets the camera\'s frame rate', (
    tester,
  ) async {
    final all = await cameras();
    if (all.isEmpty) {
      markTestSkipped('No camera (or not macOS).');
      return;
    }
    plugin.yuv420LumaOnly = true;
    addTearDown(() => plugin.yuv420LumaOnly = false);
    for (final camera in all) {
      for (final requested in [15, 30, 60]) {
        final cameraId = await plugin.createCameraWithSettings(
          camera,
          MediaSettings(
            resolutionPreset: ResolutionPreset.high,
            fps: requested,
          ),
        );
        try {
          await plugin.initializeCamera(
            cameraId,
            imageFormatGroup: ImageFormatGroup.yuv420,
          );
          final format = plugin.captureFormat(cameraId)!;
          final (fps, frame) = await measure(cameraId);
          // ignore: avoid_print
          print(
            '[capture-format] ${camera.name} fps $requested: $format; '
            'delivered ${fps.toStringAsFixed(1)} fps '
            '(${frame.width}x${frame.height})',
          );
          // the preset's size, as without fps
          expect((format.outputWidth, format.outputHeight), (1280, 720));
          final rate = expectedRate(format.format, requested.toDouble());
          expect(format.frameRate, closeTo(rate, 0.05));
          // the camera may slow down (in dim light) to minFrameRate
          expect(fps, lessThan(rate * 1.15));
          expect(fps, greaterThan(format.minFrameRate! * 0.85));
        } finally {
          await plugin.dispose(cameraId);
        }
      }
    }
  }, timeout: const Timeout(Duration(minutes: 5)));

  testWidgets('an explicit format request is captured exactly', (tester) async {
    final all = await cameras();
    if (all.isEmpty) {
      markTestSkipped('No camera (or not macOS).');
      return;
    }
    for (final camera in all) {
      final formats = await plugin.availableFormats(camera);
      expect(formats, isNotEmpty);
      // ignore: avoid_print
      print(
        '[capture-format] ${camera.name} offers:\n  ${formats.join('\n  ')}',
      );
      final landscape = formats.where((f) => f.width >= f.height).toList();
      int area(CameraDesktopDeviceFormat f) => f.width * f.height;
      // the fastest format (largest among those), and the largest (fastest
      // among those)
      final fastest = landscape.reduce(
        (a, b) =>
            b.maxFrameRate > a.maxFrameRate ||
                (b.maxFrameRate == a.maxFrameRate && area(b) > area(a))
            ? b
            : a,
      );
      final largest = landscape.reduce(
        (a, b) =>
            area(b) > area(a) ||
                (area(b) == area(a) && b.maxFrameRate > a.maxFrameRate)
            ? b
            : a,
      );
      for (final wanted in {fastest, largest}) {
        final request = CameraDesktopFormatRequest.of(
          wanted,
          frameRate: wanted.maxFrameRate,
          fixedFrameRate: true,
        );
        plugin.setCaptureFormatRequest(camera, request);
        // the preset doesn't matter
        final cameraId = await plugin.createCameraWithSettings(
          camera,
          const MediaSettings(resolutionPreset: ResolutionPreset.low),
        );
        try {
          await plugin.initializeCamera(cameraId);
          final format = plugin.captureFormat(cameraId)!;
          final (fps, frame) = await measure(cameraId);
          // ignore: avoid_print
          print(
            '[capture-format] ${camera.name} requested $request: $format; '
            'delivered ${fps.toStringAsFixed(1)} fps',
          );
          expect(
            (
              format.format.width,
              format.format.height,
              format.format.mediaSubType,
            ),
            (wanted.width, wanted.height, wanted.mediaSubType),
          );
          expect(
            (format.outputWidth, format.outputHeight),
            (wanted.width, wanted.height),
          );
          expect((frame.width, frame.height), (wanted.width, wanted.height));
          expect(format.frameRate, closeTo(wanted.maxFrameRate, 0.05));
          expect(format.minFrameRate, closeTo(wanted.maxFrameRate, 0.05));
          expect(fps, closeTo(wanted.maxFrameRate, wanted.maxFrameRate * 0.15));
        } finally {
          await plugin.dispose(cameraId);
          plugin.setCaptureFormatRequest(camera, null);
        }
      }
    }
  }, timeout: const Timeout(Duration(minutes: 5)));

  testWidgets('a format the camera lacks fails initialization', (tester) async {
    final all = await cameras();
    if (all.isEmpty) {
      markTestSkipped('No camera (or not macOS).');
      return;
    }
    final camera = all.first;
    plugin.setCaptureFormatRequest(
      camera,
      const CameraDesktopFormatRequest(width: 123, height: 45),
    );
    addTearDown(() => plugin.setCaptureFormatRequest(camera, null));
    final cameraId = await plugin.createCamera(camera, ResolutionPreset.high);
    try {
      await expectLater(
        plugin.initializeCamera(cameraId),
        throwsA(
          isA<CameraException>().having(
            (e) => e.code,
            'code',
            'format_unavailable',
          ),
        ),
      );
    } finally {
      await plugin.dispose(cameraId);
    }
  });
}

<h1 align="center">camera_desktop</h1>

<p align="center">
<a href="https://flutter.dev"><img src="https://img.shields.io/badge/Platform-Flutter-02569B?logo=flutter" alt="Platform"></a>
<a href="https://dart.dev"><img src="https://img.shields.io/badge/language-Dart-blue" alt="Language: Dart"></a>
<br>
<a href="https://pub.dev/packages/camera_desktop"><img src="https://img.shields.io/pub/v/camera_desktop?label=pub.dev&labelColor=333940&logo=dart" alt="Pub Version"></a>
<a href="https://pub.dev/packages/camera_desktop/score"><img src="https://img.shields.io/pub/points/camera_desktop?color=2E8B57&label=pub%20points" alt="pub points"></a>
<a href="https://github.com/hugocornellier/camera_desktop/actions/workflows/ci.yml"><img src="https://github.com/hugocornellier/camera_desktop/actions/workflows/ci.yml/badge.svg" alt="Flutter CI"></a>
<a href="https://github.com/hugocornellier/camera_desktop/blob/main/LICENSE"><img src="https://img.shields.io/badge/License-MIT-007A88.svg" alt="License"></a>
</p>

A Flutter camera plugin for desktop platforms. Implements
[`camera_platform_interface`](https://pub.dev/packages/camera_platform_interface)
so it works seamlessly with the standard
[`camera`](https://pub.dev/packages/camera) package and `CameraController`.

## Platform Support

| Platform | Backend | Status |
|----------|---------|--------|
| **Linux** | GStreamer + V4L2 | Included |
| **macOS** | AVFoundation | Included |
| **Windows** | Media Foundation | Included |

## Installation

Add `camera_desktop` alongside `camera` in your `pubspec.yaml`:

```yaml
dependencies:
  camera: ^0.11.0
  camera_desktop: ^2.1.0
```

That's it. All three desktop platforms are covered, no additional packages needed.

## Usage

Use the standard `camera` package API:

```dart
import 'package:camera/camera.dart';

final cameras = await availableCameras();
final controller = CameraController(cameras.first, ResolutionPreset.high);
await controller.initialize();

// Preview
CameraPreview(controller);

// Capture
final file = await controller.takePicture();

// Record
await controller.startVideoRecording();
final video = await controller.stopVideoRecording();
```

### Advanced Settings

`CameraController` (camera 0.11.x+) accepts optional `fps`, `videoBitrate`, and
`audioBitrate` parameters at construction time:

```dart
final controller = CameraController(
  cameras.first,
  ResolutionPreset.veryHigh,
  enableAudio: true,
  fps: 30,
  videoBitrate: 5000000,   // 5 Mbps
  audioBitrate: 128000,    // 128 kbps
);
```

These settings are applied during `initialize()`. To change them you must
`dispose()` the controller and create a new one, see [Limitations](#limitations).

### Resolution and frame rate on macOS

The resolution preset selects the smallest landscape format of the camera
that covers the preset's size, and frames are scaled to that size:

| Preset | Size |
|---|---|
| `low` | 320x240 |
| `medium` | 640x480 |
| `high`, `veryHigh` | 1280x720 |
| `ultraHigh`, `max` | 1920x1080 |

On macOS, `fps` also sets the most frames per second the camera delivers
(besides the recording encoder's rate). A rate the format
doesn't support falls back to the highest supported rate below it. Within a
range such as 15-30 fps the camera may slow down in dim light; USB cameras
usually offer single rates (60, 30, 25, ...), which are held fixed.

`captureFormat` reports the rate the camera is set to; it can deliver fewer
frames:
- With auto exposure, many USB cameras lengthen exposures in dim light
  whatever rate is set (one tested 60 fps camera delivered 10 fps in room
  light). More light, or a wider lens aperture, restores the rate.
- AVFoundation's `low` session preset limits the rate (to about 13 fps for a
  60 fps format in testing). An explicit format request (below) doesn't use
  it.

#### Choosing a capture format

To capture in a specific format instead, for instance 4K or a USB camera's
60 fps mode, list the camera's formats and request one before the camera is
initialized (this also works with `CameraController`):

```dart
final plugin = CameraPlatform.instance as CameraDesktopPlugin;
for (final format in await plugin.availableFormats(camera)) {
  print(format); // 420v 1920x1080 fps 60, 30, 25, 23, 20, 15, 10
}
plugin.setCaptureFormatRequest(
  camera,
  const CameraDesktopFormatRequest(width: 1920, height: 1080, frameRate: 60),
);
final controller = CameraController(camera, ResolutionPreset.high);
await controller.initialize();
print(plugin.captureFormat(controller.cameraId));
// captures 420v 1920x1080 at 60 fps, delivers BGRA 1920x1080
```

- The camera captures in a format of exactly that size, and of that
  `mediaSubType` when one is given: `420v`, `yuvs` (uncompressed "YUY2"),
  `dmb1` (MJPEG), and so on. AVFoundation decodes any of them into the
  delivered pixel format. Without a `mediaSubType`, the first matching format
  that supports `frameRate` is used, else the first.
- Frames are delivered at the format's own size, whatever the preset.
- `frameRate` (else `fps`) sets the rate as above; `fixedFrameRate: true`
  keeps the camera from slowing down in dim light.
- When the camera has no such format, `initialize()` fails with
  `format_unavailable`.

`captureFormat(cameraId)` reports the format, frame rate, and delivered size
and pixel format of every initialized camera, whether chosen by preset or by
request. To list the formats of every connected camera without running an
app, use `swift tool/list_camera_formats.swift`.

## Platform-Specific Setup

### Linux

Install GStreamer development libraries:

```bash
# Ubuntu/Debian
sudo apt install libgstreamer1.0-dev libgstreamer-plugins-base1.0-dev gstreamer1.0-plugins-good

# Fedora
sudo dnf install gstreamer1-devel gstreamer1-plugins-base-devel gstreamer1-plugins-good

# Arch
sudo pacman -S gstreamer gst-plugins-base gst-plugins-good
```

### macOS

Add camera and microphone usage descriptions to your `Info.plist`:

```xml
<key>NSCameraUsageDescription</key>
<string>This app needs camera access.</string>
<key>NSMicrophoneUsageDescription</key>
<string>This app needs microphone access for video recording.</string>
```

For sandboxed apps, add to your entitlements:

```xml
<key>com.apple.security.device.camera</key>
<true/>
<key>com.apple.security.device.audio-input</key>
<true/>
```

### Windows

No additional setup required.

## Features

| Feature | Linux | macOS | Windows |
|---------|-------|-------|---------|
| Camera enumeration | Yes | Yes | Yes |
| Live preview | Yes | Yes | Yes |
| Photo capture | Yes | Yes | Yes |
| Video recording | Yes | Yes | Yes |
| Image streaming | Yes | Yes | Yes |
| Audio recording | Yes | Yes | Yes |
| Resolution presets | Yes | Yes | Yes |
| Custom FPS | Yes | Yes | Yes |
| Video bitrate control | Yes | Yes | Yes |
| Audio bitrate control | Yes | Yes | Yes |
| Mirror control | Yes | Yes | No (handled in Flutter) |

## Mirror / Flip Behavior

On **macOS** and **Linux**, the preview frames are mirrored at the native capture
level (like a webcam selfie view), so `buildPreview()` returns the texture as-is.
The mirror state can be toggled at runtime via `setMirror()`:

```dart
import 'package:camera_desktop/camera_desktop.dart';

// Toggle mirror at runtime (macOS & Linux only)
final plugin = CameraDesktopPlugin();
await plugin.setMirror(cameraId, false); // disable mirror
await plugin.setMirror(cameraId, true);  // re-enable mirror
```

On **Windows**, the native backend does not mirror, so `buildPreview()` wraps the
preview in a horizontal `Transform` in Flutter:

```dart
if (Platform.isWindows) {
  return Transform(
    alignment: Alignment.center,
    transform: Matrix4.diagonal3Values(-1, 1, 1),
    child: Texture(textureId: textureId),
  );
}
```

The same applies to video playback. Recorded files from macOS/Linux are already
mirrored, while Windows recordings need a Flutter-side flip if you want a
mirror-style playback.

Image stream frames on macOS and Linux come from the same mirrored capture as
the preview and follow `setMirror()`. On Windows the mirroring is applied only
to the preview widget, so stream frames are **not** mirrored: flip any overlay
you draw from stream coordinates on top of the Windows preview.

## Image Stream Format

By default, frames from `startImageStream` use the same format on every desktop
platform, matching `camera` on iOS and macOS:

- `image.format.group` is `ImageFormatGroup.bgra8888` and `image.format.raw` is
  `'BGRA'`.
- There is a single plane with 4 bytes per pixel in **B, G, R, A** order.
- Rows can be padded (macOS in particular), so always use
  `planes[0].bytesPerRow` as the row stride rather than `width * 4`.

With [`package:image`](https://pub.dev/packages/image):

```dart
final plane = image.planes[0];
final decoded = img.Image.fromBytes(
  width: image.width,
  height: image.height,
  bytes: plane.bytes.buffer,
  bytesOffset: plane.bytes.offsetInBytes,
  rowStride: plane.bytesPerRow,
  numChannels: 4,
  order: img.ChannelOrder.bgra,
);
```

### YUV 4:2:0 on macOS

Since 2.1.0, `ImageFormatGroup.yuv420` on macOS works as it does with `camera`
on iOS (`camera_avfoundation`): the camera captures bi-planar 4:2:0 video range
(NV12, `kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange`), and stream frames
have the same layout as on iOS. Earlier versions ignored the request and
streamed BGRA.

```dart
final controller = CameraController(
  camera,
  ResolutionPreset.high,
  imageFormatGroup: ImageFormatGroup.yuv420,
);
```

- `image.format.group` is `ImageFormatGroup.yuv420` and `image.format.raw` is
  `875704438` (`'420v'`).
- `planes[0]` is the luma (Y) plane, one byte per pixel at full resolution. It
  is a grayscale image, ready for computer vision without color conversion.
- `planes[1]` is the interleaved chroma (Cb, Cr) plane at half the width and
  height, 2 bytes per sample.
- Use each plane's `bytesPerRow` as its row stride.

Frames are a third of the size of BGRA (1.5 instead of 4 bytes per pixel),
and the camera produces 4:2:0 natively, so no conversion happens on capture.
The preview, `takePicture` and video recording work the same in either format.

Two macOS options, set on the plugin before the camera is initialized, suit
computer vision that only needs a grayscale image:

```dart
final plugin = CameraPlatform.instance as CameraDesktopPlugin;
plugin.yuv420FullRange = true; // '420f': luma 0-255, raw 875704422
plugin.yuv420LumaOnly = true;  // stream frames carry only planes[0]
```

- `yuv420FullRange` captures full range (`420f`, luma 0 to 255, like an 8-bit
  grayscale image) instead of video range (luma 16 to 235).
- `yuv420LumaOnly` leaves the chroma plane out of image stream frames: a
  third less copying, and `planes` has a single, grayscale plane. The
  preview, photos and recordings keep their color.

Linux and Windows ignore the requested `imageFormatGroup` and stream BGRA, so
check `image.format.group` when supporting several platforms. Other groups
(`jpeg`, `nv21`) fall back to BGRA everywhere, as on iOS.

## Platform Capabilities

Query what the current platform supports at runtime:

```dart
import 'package:camera_desktop/camera_desktop.dart';

final caps = await CameraDesktopPlugin().getPlatformCapabilities();
// caps['supportsMirrorControl'] == true  (macOS & Linux)
// caps['supportsVideoFpsControl'] == true
// caps['supportsVideoBitrateControl'] == true
// caps['supportsAudioBitrateControl'] == true
```

This is useful when building UIs that conditionally expose controls based on the
running platform.

## Limitations

Desktop cameras generally do not support mobile-oriented features:

- Flash/torch control
- Exposure/focus point selection
- Zoom (beyond 1.0x)
- Device orientation changes
- Pause/resume video recording

These methods either no-op or throw `CameraException` as appropriate.

`fps`, `videoBitrate`, and `audioBitrate` are applied at initialization and cannot
be changed on a running controller. To update them, `dispose()` the controller and
create a new one with the desired settings.

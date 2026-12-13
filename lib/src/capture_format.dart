/// A range of frame rates a camera format supports. When [min] equals [max]
/// it is a single rate; USB cameras usually list several single rates
/// (60, 30, 25, ...) rather than one range.
class CameraDesktopFrameRateRange {
  /// Creates a frame rate range.
  const CameraDesktopFrameRateRange(this.min, this.max);

  /// Builds a range from the map the native side sends.
  factory CameraDesktopFrameRateRange.fromMap(Map<Object?, Object?> map) =>
      CameraDesktopFrameRateRange(
        (map['min']! as num).toDouble(),
        (map['max']! as num).toDouble(),
      );

  /// The lowest frame rate of the range.
  final double min;

  /// The highest frame rate of the range.
  final double max;

  @override
  String toString() => min == max ? _rate(max) : '${_rate(min)}-${_rate(max)}';
}

/// [fps] as a whole number when it is one (USB cameras report 60.00024 and
/// the like), else with two decimals (29.97).
String _rate(double fps) => (fps - fps.round()).abs() < 0.01
    ? '${fps.round()}'
    : fps.toStringAsFixed(2);

/// One format a camera can capture in (macOS: an `AVCaptureDevice.Format`),
/// from [CameraDesktopPlugin.availableFormats].
class CameraDesktopDeviceFormat {
  /// Creates a device format description.
  const CameraDesktopDeviceFormat({
    required this.width,
    required this.height,
    required this.mediaSubType,
    required this.frameRateRanges,
  });

  /// Builds a format from the map the native side sends.
  factory CameraDesktopDeviceFormat.fromMap(Map<Object?, Object?> map) =>
      CameraDesktopDeviceFormat(
        width: map['width']! as int,
        height: map['height']! as int,
        mediaSubType: map['mediaSubType']! as String,
        frameRateRanges: [
          for (final r in map['frameRateRanges']! as List<Object?>)
            CameraDesktopFrameRateRange.fromMap(r! as Map<Object?, Object?>),
        ],
      );

  /// Frame size the camera delivers in this format.
  final int width;

  /// Frame size the camera delivers in this format.
  final int height;

  /// How the camera encodes frames in this format, as a four-character code:
  /// for instance `420v` (4:2:0 YUV), `yuvs` or `2vuy` (uncompressed 4:2:2
  /// YUV, "YUY2" on USB cameras) or `dmb1` (MJPEG). AVFoundation decodes any
  /// of them into the output pixel format.
  final String mediaSubType;

  /// The frame rates the format supports.
  final List<CameraDesktopFrameRateRange> frameRateRanges;

  /// The highest frame rate the format supports.
  double get maxFrameRate =>
      frameRateRanges.fold(0, (max, r) => r.max > max ? r.max : max);

  /// Whether the format supports [fps] (within 0.01).
  bool supportsFrameRate(double fps) =>
      frameRateRanges.any((r) => fps >= r.min - 0.01 && fps <= r.max + 0.01);

  @override
  String toString() =>
      '$mediaSubType ${width}x$height fps ${frameRateRanges.join(', ')}';
}

/// An explicit capture format for a camera (macOS), set with
/// [CameraDesktopPlugin.setCaptureFormatRequest] before the camera is
/// initialized. It replaces the resolution preset's choice: the camera
/// captures in a format of exactly [width] x [height] (and [mediaSubType],
/// when given), and frames are delivered at that size, never scaled.
/// Initialization fails with `format_unavailable` when the camera has no such
/// format; see [CameraDesktopPlugin.availableFormats].
class CameraDesktopFormatRequest {
  /// Creates a format request.
  const CameraDesktopFormatRequest({
    required this.width,
    required this.height,
    this.mediaSubType,
    this.frameRate,
    this.fixedFrameRate = false,
  });

  /// Requests [format] itself, optionally at [frameRate].
  CameraDesktopFormatRequest.of(
    CameraDesktopDeviceFormat format, {
    double? frameRate,
    bool fixedFrameRate = false,
  }) : this(
         width: format.width,
         height: format.height,
         mediaSubType: format.mediaSubType,
         frameRate: frameRate,
         fixedFrameRate: fixedFrameRate,
       );

  /// The frame size to capture at.
  final int width;

  /// The frame size to capture at.
  final int height;

  /// The encoding to capture in (see [CameraDesktopDeviceFormat.mediaSubType]),
  /// or null for any. When several formats match, the first (in the camera's
  /// order) that supports [frameRate] is used, else the first.
  final String? mediaSubType;

  /// The frame rate to run the camera at; overrides `MediaSettings.fps`
  /// (which then only sets the recording encoder's rate). When the format
  /// doesn't support it, the highest supported rate below it is used (or
  /// the lowest, when it is below them all). Null: `MediaSettings.fps`, or
  /// the camera's own rate.
  final double? frameRate;

  /// Hold [frameRate] fixed. By default it is the most the camera runs at,
  /// and the camera may slow down within the rate's range, to expose longer
  /// in dim light. A single-rate range (common on USB cameras) is always
  /// fixed.
  final bool fixedFrameRate;

  /// The map sent to the native side.
  Map<String, Object?> toMap() => {
    'width': width,
    'height': height,
    'mediaSubType': mediaSubType,
    'frameRate': frameRate,
    'fixedFrameRate': fixedFrameRate,
  };

  @override
  String toString() =>
      '${mediaSubType ?? 'any'} ${width}x$height'
      '${frameRate == null ? '' : ' at ${_rate(frameRate!)} fps'}'
      '${fixedFrameRate ? ' (fixed)' : ''}';
}

/// The format a camera captures in (macOS only), from
/// [CameraDesktopPlugin.captureFormat]: the one the resolution preset
/// selected, or the app's [CameraDesktopFormatRequest].
class CameraDesktopCaptureFormat {
  /// Creates a capture format description.
  const CameraDesktopCaptureFormat({
    required this.format,
    required this.frameRate,
    required this.minFrameRate,
    required this.outputWidth,
    required this.outputHeight,
    required this.outputPixelFormat,
    required this.lumaOnly,
  });

  /// Builds the description from the map the native side sends, or returns
  /// null when it has none.
  static CameraDesktopCaptureFormat? fromMap(Map<Object?, Object?>? map) {
    if (map == null || map['width'] == null) return null;
    return CameraDesktopCaptureFormat(
      format: CameraDesktopDeviceFormat.fromMap(map),
      frameRate: (map['frameRate'] as num?)?.toDouble(),
      minFrameRate: (map['minFrameRate'] as num?)?.toDouble(),
      outputWidth: map['outputWidth']! as int,
      outputHeight: map['outputHeight']! as int,
      outputPixelFormat: map['outputPixelFormat']! as String,
      lumaOnly: map['lumaOnly'] as bool? ?? false,
    );
  }

  /// The camera's active format.
  final CameraDesktopDeviceFormat format;

  /// The most frames per second the camera is set to deliver, or null when
  /// unknown.
  final double? frameRate;

  /// The fewest frames per second the camera may slow down to (in dim
  /// light), or null when unknown. Equal to [frameRate] when the rate is
  /// fixed.
  final double? minFrameRate;

  /// Size of the frames the app receives: the preset's size, or [format]'s
  /// for a [CameraDesktopFormatRequest].
  final int outputWidth;

  /// Size of the frames the app receives.
  final int outputHeight;

  /// Pixel format of the frames the app receives, as a four-character code:
  /// `BGRA`, `420v` or `420f`.
  final String outputPixelFormat;

  /// Whether image stream frames carry only their luma (Y) plane.
  final bool lumaOnly;

  @override
  String toString() {
    final rate = switch ((minFrameRate, frameRate)) {
      (_, null) => '',
      (final lo?, final hi?) when lo < hi - 0.01 =>
        ' at ${_rate(lo)}-${_rate(hi)} fps',
      (_, final hi?) => ' at ${_rate(hi)} fps',
    };
    return 'captures ${format.mediaSubType} '
        '${format.width}x${format.height}$rate, '
        'delivers $outputPixelFormat ${outputWidth}x$outputHeight'
        '${lumaOnly ? ' (luma only)' : ''}';
  }
}

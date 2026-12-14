import AVFoundation
import FlutterMacOS
import QuartzCore

// ImageStreamFFI lives in ImageStreamFFI.swift.

/// Manages a single camera session, AVCaptureSession lifecycle, preview texture,
/// photo capture, video recording, and image streaming.
///
/// One CameraSession instance exists per active camera (identified by cameraId).
class CameraSession: NSObject {
    let cameraId: Int
    private(set) var textureId: Int64 = -1

    private let config: CameraConfig
    private var captureSession: AVCaptureSession?
    private var videoDevice: AVCaptureDevice?
    private var videoOutput: AVCaptureVideoDataOutput?
    private var audioOutput: AVCaptureAudioDataOutput?
    private var texture: CameraTexture?
    private weak var textureRegistry: FlutterTextureRegistry?
    private weak var methodChannel: FlutterMethodChannel?

    private let captureQueue = DispatchQueue(label: "com.hugocornellier.camera_desktop.capture")
    private let audioQueue = DispatchQueue(label: "com.hugocornellier.camera_desktop.audio")
    private let sessionQueue = DispatchQueue(label: "com.hugocornellier.camera_desktop.session")
    private let bufferLock = UnfairLock()
    private let flagsLock = UnfairLock()

    private var lastTextureNotification: CFTimeInterval = 0
    private let textureNotificationInterval: CFTimeInterval = 1.0 / 120.0

    private var recordHandler = RecordHandler()
    private let imageStreamFFI = ImageStreamFFI()
    private var _previewPaused = false
    private var _imageStreaming = false
    private var _isDisposed = false
    private var latestBuffer: CVPixelBuffer?

    private var previewPaused: Bool {
        get { flagsLock.lock(); defer { flagsLock.unlock() }; return _previewPaused }
        set { flagsLock.lock(); _previewPaused = newValue; flagsLock.unlock() }
    }

    private var imageStreaming: Bool {
        get { flagsLock.lock(); defer { flagsLock.unlock() }; return _imageStreaming }
        set { flagsLock.lock(); _imageStreaming = newValue; flagsLock.unlock() }
    }

    /// Pixel format of the video output, chosen by `initialize`'s
    /// `imageFormatGroup` (BGRA unless `yuv420` is requested).
    private var pixelFormat: OSType = kCVPixelFormatType_32BGRA

    /// Whether image stream frames of a 4:2:0 `pixelFormat` carry only the
    /// luma (Y) plane: grayscale, without copying the chroma plane.
    private var lumaOnly = false

    private var pixelFormatName: String {
        CaptureFormatChooser.fourCC(pixelFormat)
    }

    /// The app's explicit capture format request, if any (`initialize`).
    private var formatRequest: CaptureFormatChooser.Request?

    private var actualWidth: Int = 0
    private var actualHeight: Int = 0
    private var firstFrameReceived = false

    /// Pending initialization result callback, called when the first frame arrives.
    private var pendingInitResult: FlutterResult?

    struct CameraConfig {
        let deviceId: String
        let resolutionPreset: Int
        let enableAudio: Bool
        /// Recording's encoder hint (5...60; 30 unless the app asked).
        let targetFps: Int
        /// The frame rate the app asked for, or nil to keep the camera's.
        var requestedFps: Int? = nil
        let targetBitrate: Int
        let audioBitrate: Int
    }

    init(cameraId: Int, config: CameraConfig,
         textureRegistry: FlutterTextureRegistry,
         methodChannel: FlutterMethodChannel) {
        self.cameraId = cameraId
        self.config = config
        self.textureRegistry = textureRegistry
        self.methodChannel = methodChannel
        super.init()
    }

    // MARK: - Texture Registration

    /// Registers a FlutterTexture and returns the texture ID.
    func registerTexture() -> Int64 {
        let tex = CameraTexture()
        texture = tex
        guard let registry = textureRegistry else { return -1 }
        textureId = registry.register(tex)
        return textureId
    }

    // MARK: - Initialization

    /// Maps a Dart `ImageFormatGroup` name to the video output's pixel format,
    /// like `camera_avfoundation`: `yuv420` selects 4:2:0 bi-planar (NV12),
    /// video range (`420v`, luma 16-235) unless [fullRange] (`420f`, luma
    /// 0-255); anything else, including `unknown` and unsupported groups,
    /// selects BGRA.
    static func pixelFormat(forImageFormatGroup group: String?, fullRange: Bool = false) -> OSType {
        guard group == "yuv420" else { return kCVPixelFormatType_32BGRA }
        return fullRange
            ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
            : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    }

    /// Initializes the AVCaptureSession. Responds asynchronously when the first frame arrives.
    func initialize(pixelFormat: OSType = kCVPixelFormatType_32BGRA,
                    lumaOnly: Bool = false,
                    formatRequest: CaptureFormatChooser.Request? = nil,
                    result: @escaping FlutterResult) {
        self.pixelFormat = pixelFormat
        self.formatRequest = formatRequest
        self.lumaOnly = lumaOnly && pixelFormat != kCVPixelFormatType_32BGRA
        AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
            guard let self = self else { return }
            if !granted {
                DispatchQueue.main.async {
                    result(FlutterError(code: "permission_denied",
                                        message: "Camera permission was denied",
                                        details: nil))
                }
                return
            }
            self.sessionQueue.async {
                self.setupSession(result: result)
            }
        }
    }

    private func setupSession(result: @escaping FlutterResult) {
        let session = AVCaptureSession()

        // Find the video device FIRST so we can validate preset support against it.
        let devices = AVCaptureDevice.captureDevices(mediaType: .video)
        let exactMatch = devices.first(where: { $0.uniqueID == config.deviceId })
        if exactMatch == nil {
        }
        guard let device = exactMatch ?? devices.first else {
            DispatchQueue.main.async {
                result(FlutterError(code: "no_camera",
                                    message: "No camera device found for ID: \(self.config.deviceId)",
                                    details: nil))
            }
            return
        }
        videoDevice = device

        // Select preset based on what the device actually supports. An
        // explicit format request replaces the preset, but the session preset
        // still matters: `.low` holds a USB camera's 1920x1080 60 fps format
        // to about 13 fps even once that format is active, while `.high`
        // limits no format (macOS has no `.inputPriority`).
        let desiredPreset = formatRequest != nil
            ? .high : DeviceEnumerator.sessionPreset(for: config.resolutionPreset)
        let fallbackPresets: [AVCaptureSession.Preset] = [.hd1920x1080, .hd1280x720, .high, .medium]
        var chosenPreset: AVCaptureSession.Preset = .medium
        if device.supportsSessionPreset(desiredPreset) && session.canSetSessionPreset(desiredPreset) {
            chosenPreset = desiredPreset
        } else {
            for fp in fallbackPresets {
                if device.supportsSessionPreset(fp) && session.canSetSessionPreset(fp) {
                    chosenPreset = fp
                    break
                }
            }
        }
        session.sessionPreset = chosenPreset

        // Configure device.
        do {
            try device.lockForConfiguration()
            if device.isFocusModeSupported(.continuousAutoFocus) {
                device.focusMode = .continuousAutoFocus
            }
            if device.isExposureModeSupported(.continuousAutoExposure) {
                device.exposureMode = .continuousAutoExposure
            }
            device.unlockForConfiguration()
        } catch {
            // Non-fatal, continue with default settings.
        }

        // Add video input.
        do {
            let videoInput = try AVCaptureDeviceInput(device: device)
            let canAdd = session.canAddInput(videoInput)
            guard canAdd else {
                DispatchQueue.main.async {
                    result(FlutterError(code: "input_failed",
                                        message: "canAddInput returned false for device=\(device.uniqueID) preset=\(chosenPreset.rawValue) format=\(self.pixelFormatName)",
                                        details: nil))
                }
                return
            }
            session.addInput(videoInput)
        } catch {
            let message = error.localizedDescription
            DispatchQueue.main.async {
                result(FlutterError(code: "input_failed",
                                    message: "Failed to create video input: \(message)",
                                    details: nil))
            }
            return
        }

        // Add audio input if enabled.
        if config.enableAudio {
            let audioDevices = AVCaptureDevice.captureDevices(mediaType: .audio)
            let audioDevice = audioDevices.first
            if let audioDevice = audioDevice {
                do {
                    let audioInput = try AVCaptureDeviceInput(device: audioDevice)
                    if session.canAddInput(audioInput) {
                        session.addInput(audioInput)
                    }
                } catch {
                    // Non-fatal, continue without audio.
                }
            }
        }

        // Add video output.
        let vOutput = AVCaptureVideoDataOutput()
        vOutput.alwaysDiscardsLateVideoFrames = true
        vOutput.videoSettings = [
            kCVPixelBufferPixelFormatTypeKey as String: pixelFormat,
        ]
        vOutput.setSampleBufferDelegate(self, queue: captureQueue)
        let canAddOutput = session.canAddOutput(vOutput)
        guard canAddOutput else {
            DispatchQueue.main.async {
                result(FlutterError(code: "output_failed",
                                    message: "canAddOutput returned false for device=\(device.uniqueID) preset=\(chosenPreset.rawValue) format=\(self.pixelFormatName)",
                                    details: nil))
            }
            return
        }
        session.addOutput(vOutput)
        videoOutput = vOutput

        // macOS keeps the device's active format (1920x1080 on a MacBook Pro
        // camera) whatever the session preset, and frames arrive at that size.
        // Select the format for the preset (or the app's explicit request), and
        // set the requested frame rate (see `configureCaptureFormat`).
        let heldForFormat: Bool
        do {
            heldForFormat = try configureCaptureFormat(device: device, output: vOutput,
                                                       preset: chosenPreset)
        } catch {
            let message = "\(error)"
            DispatchQueue.main.async {
                result(FlutterError(code: "format_unavailable", message: message, details: nil))
            }
            return
        }

        // Mirror at the capture source so all consumers get mirrored frames.
        if let connection = vOutput.connection(with: .video) {
            if connection.isVideoMirroringSupported {
                connection.automaticallyAdjustsVideoMirroring = false
                connection.isVideoMirrored = true
            }
        } else {
        }

        // Add audio output if enabled.
        if config.enableAudio {
            let aOutput = AVCaptureAudioDataOutput()
            aOutput.setSampleBufferDelegate(self, queue: audioQueue)
            if session.canAddOutput(aOutput) {
                session.addOutput(aOutput)
            }
            audioOutput = aOutput
        }

        // Subscribe to runtime error and interruption notifications.
        let nc = NotificationCenter.default
        nc.addObserver(self,
                       selector: #selector(sessionRuntimeError(_:)),
                       name: .AVCaptureSessionRuntimeError,
                       object: session)
        nc.addObserver(self,
                       selector: #selector(sessionWasInterrupted(_:)),
                       name: .AVCaptureSessionWasInterrupted,
                       object: session)
        nc.addObserver(self,
                       selector: #selector(sessionInterruptionEnded(_:)),
                       name: .AVCaptureSessionInterruptionEnded,
                       object: session)

        captureSession = session
        pendingInitResult = result
        firstFrameReceived = false

        // Start running, the first frame callback will respond to the pending result.
        session.startRunning()
        // Held until now: starting the session otherwise re-applies the preset's format.
        if heldForFormat { device.unlockForConfiguration() }

        // Timeout: if no frame arrives in 15 seconds, fail.
        DispatchQueue.main.asyncAfter(deadline: .now() + 15.0) { [weak self] in
            guard let self = self, let pending = self.pendingInitResult else { return }
            self.pendingInitResult = nil
            pending(FlutterError(code: "initialization_timeout",
                                 message: "Camera initialization timed out, no frames received",
                                 details: nil))
        }
    }

    @objc private func sessionRuntimeError(_ notification: Notification) {
        let error = notification.userInfo?[AVCaptureSessionErrorKey] as? Error
        let message = error?.localizedDescription ?? "Unknown runtime error"
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.methodChannel?.invokeMethod("cameraError", arguments: [
                "cameraId": self.cameraId,
                "message": message,
            ])
        }
    }

    @objc private func sessionWasInterrupted(_ notification: Notification) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.methodChannel?.invokeMethod("cameraError", arguments: [
                "cameraId": self.cameraId,
                "message": "Camera session interrupted",
            ])
        }
    }

    @objc private func sessionInterruptionEnded(_ notification: Notification) {
    }

    // MARK: - Photo Capture

    func takePicture(result: @escaping FlutterResult) {
        bufferLock.lock()
        let buffer = latestBuffer
        bufferLock.unlock()

        guard let buffer = buffer else {
            result(FlutterError(code: "no_frame",
                                message: "No frame available for capture",
                                details: nil))
            return
        }

        let path = PhotoHandler.generatePath(cameraId: cameraId)
        sessionQueue.async {
            let success = PhotoHandler.takePicture(from: buffer, outputPath: path)
            DispatchQueue.main.async {
                if success {
                    result(path)
                } else {
                    result(FlutterError(code: "capture_failed",
                                        message: "Failed to write JPEG to disk",
                                        details: nil))
                }
            }
        }
    }

    // MARK: - Video Recording

    func startVideoRecording(result: @escaping FlutterResult) {
        let enableAudio = config.enableAudio

        sessionQueue.async { [self] in
            do {
                _ = try self.recordHandler.startRecording(
                    width: self.actualWidth,
                    height: self.actualHeight,
                    targetFps: self.config.targetFps,
                    targetBitrate: self.config.targetBitrate,
                    audioBitrate: self.config.audioBitrate,
                    enableAudio: enableAudio
                )
                DispatchQueue.main.async { result(nil) }
            } catch {
                let message = error.localizedDescription
                DispatchQueue.main.async {
                    result(FlutterError(code: "recording_failed",
                                        message: "Failed to start recording: \(message)",
                                        details: nil))
                }
            }
        }
    }

    func stopVideoRecording(result: @escaping FlutterResult) {
        guard recordHandler.isRecording else {
            result(FlutterError(code: "not_recording",
                                message: "No recording in progress",
                                details: nil))
            return
        }

        recordHandler.stopRecording { path in
            DispatchQueue.main.async {
                if let path = path {
                    result(path)
                } else {
                    result(FlutterError(code: "recording_failed",
                                        message: "Failed to finalize recording",
                                        details: nil))
                }
            }
        }
    }

    // MARK: - Image Streaming

    func startImageStream() {
        imageStreaming = true
    }

    /// Stops image streaming and reclaims the shared FFI buffers.
    ///
    /// `completion` is invoked (on the main queue) only AFTER the buffers have
    /// actually been freed, so the Dart-side `await stopImageStream` resolves
    /// only once the memory is gone. This is what closes the fast stop/restart
    /// window: were the reply sent before the free ran, a freshly-started
    /// poller could obtain — and then read — a buffer this stop is about to
    /// deallocate (stale frame / use-after-free).
    ///
    /// The free is serialized onto the capture queue so it can never race an
    /// in-flight writeFrame(): captureOutput() runs on this same serial queue,
    /// and future callbacks observe imageStreaming == false and skip
    /// writeFrame() entirely, so by the time this block runs no writer is
    /// active and none will start.
    func stopImageStream(completion: @escaping () -> Void) {
        imageStreaming = false
        captureQueue.async { [weak self] in
            self?.imageStreamFFI.releaseBuffers()
            DispatchQueue.main.async {
                completion()
            }
        }
    }

    // MARK: - FFI Image Stream Access

    func getImageStreamBufferPointer() -> UnsafeMutableRawPointer? {
        return imageStreamFFI.getBufferPointer()
    }

    func registerImageStreamCallback(_ callback: @convention(c) (Int32) -> Void) {
        imageStreamFFI.registerCallback(callback)
    }

    func unregisterImageStreamCallback() {
        imageStreamFFI.unregisterCallback()
    }

    // MARK: - Preview Control

    func pausePreview() {
        previewPaused = true
    }

    func resumePreview() {
        previewPaused = false
    }

    // MARK: - Mirror Control

    /// Toggles horizontal mirroring on the live video output connection.
    /// Can be called while the session is running, no restart needed.
    func setMirror(mirrored: Bool) {
        sessionQueue.async { [self] in
            guard let connection = self.videoOutput?.connection(with: .video) else {
                return
            }
            guard connection.isVideoMirroringSupported else {
                return
            }
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = mirrored
        }
    }

    // MARK: - Disposal

    /// Disposes the camera session. Safe to call multiple times (idempotent).
    ///
    /// Synchronously unregisters the FFI callback, stops image streaming, stops
    /// the AVCaptureSession (which blocks until all in-flight delegate calls
    /// complete), and tears down the session graph. After this method returns,
    /// the capture queue will not invoke any more callbacks.
    /// Texture unregistration and the cameraClosing event are dispatched to the
    /// main queue as they require UI-thread access.
    func dispose() {
        // Idempotency guard, first caller wins.
        flagsLock.lock()
        if _isDisposed { flagsLock.unlock(); return }
        _isDisposed = true
        _imageStreaming = false
        flagsLock.unlock()


        // Null out the FFI callback under lock, guarantees no in-flight
        // invocation reaches Dart after this returns.
        imageStreamFFI.unregisterCallback()

        // Remove notification observers before stopping the session.
        NotificationCenter.default.removeObserver(self)

        // stopRunning() blocks until all in-flight AVCaptureOutput delegate
        // calls have returned, so after this line captureOutput() cannot fire.
        recordHandler.stopRecording { _ in }
        captureSession?.stopRunning()
        captureSession = nil
        videoDevice = nil
        videoOutput = nil
        audioOutput = nil

        // UI cleanup must happen on the main thread.
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            if self.texture != nil, let registry = self.textureRegistry {
                registry.unregisterTexture(self.textureId)
            }
            self.texture = nil
            self.methodChannel?.invokeMethod("cameraClosing", arguments: ["cameraId": self.cameraId])
        }
    }
}

// MARK: - AVCaptureVideoDataOutputSampleBufferDelegate & AVCaptureAudioDataOutputSampleBufferDelegate

extension CameraSession: AVCaptureVideoDataOutputSampleBufferDelegate,
                          AVCaptureAudioDataOutputSampleBufferDelegate {

    func captureOutput(_ output: AVCaptureOutput,
                       didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {

        // Route audio buffers to the record handler.
        if output == audioOutput {
            recordHandler.appendAudioBuffer(sampleBuffer)
            return
        }

        // Video frame handling.
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            return
        }

        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)

        // Store the latest buffer for photo capture.
        bufferLock.lock()
        latestBuffer = pixelBuffer
        bufferLock.unlock()

        // Handle first-frame initialization response.
        let isFirstFrame = !firstFrameReceived
        if isFirstFrame {
            firstFrameReceived = true
            actualWidth = width
            actualHeight = height

            DispatchQueue.main.async { [weak self] in
                guard let self = self, let pending = self.pendingInitResult else { return }
                self.pendingInitResult = nil
                var info = self.videoDevice.map(CameraSession.captureInfo) ?? [:]
                info["outputWidth"] = width
                info["outputHeight"] = height
                info["outputPixelFormat"] = CaptureFormatChooser.fourCC(
                    CVPixelBufferGetPixelFormatType(pixelBuffer))
                info["lumaOnly"] = self.lumaOnly
                pending([
                    "previewWidth": Double(width),
                    "previewHeight": Double(height),
                    "captureFormat": info,
                ])
            }
        }

        // Update the texture for Flutter preview.
        if !previewPaused || isFirstFrame {
            texture?.update(buffer: pixelBuffer)
            let now = CACurrentMediaTime()
            if isFirstFrame || (now - lastTextureNotification) >= textureNotificationInterval {
                lastTextureNotification = now
                DispatchQueue.main.async { [weak self] in
                    guard let self = self, let registry = self.textureRegistry else { return }
                    registry.textureFrameAvailable(self.textureId)
                }
            }
        }

        // Append to recording if active.
        recordHandler.appendVideoBuffer(sampleBuffer)

        // Send frame to Dart image stream if active.
        if imageStreaming {
            if imageStreamFFI.hasCallback {
                imageStreamFFI.writeFrame(pixelBuffer: pixelBuffer, cameraId: cameraId, lumaOnly: lumaOnly)
            } else {
                sendFrameOverMethodChannel(pixelBuffer, width: width, height: height)
            }
        }
    }

    /// Image stream fallback when the FFI fast path is unavailable: copies the
    /// frame into a MethodChannel message. Packed (BGRA) frames send one
    /// `bytes`/`bytesPerRow` pair; planar (NV12) frames send `formatCode` and a
    /// `planes` list, like `camera_avfoundation`. Internal (not private) so
    /// the example's RunnerTests can check the message.
    func sendFrameOverMethodChannel(_ pixelBuffer: CVPixelBuffer, width: Int, height: Int) {
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        var arguments: [String: Any] = [
            "cameraId": cameraId,
            "width": width,
            "height": height,
        ]
        if CVPixelBufferIsPlanar(pixelBuffer) {
            var planes: [[String: Any]] = []
            let planeCount = lumaOnly ? 1 : CVPixelBufferGetPlaneCount(pixelBuffer)
            for i in 0..<planeCount {
                guard let base = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, i) else { return }
                let bytesPerRow = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, i)
                let planeHeight = CVPixelBufferGetHeightOfPlane(pixelBuffer, i)
                planes.append([
                    "bytes": FlutterStandardTypedData(
                        bytes: Data(bytes: base, count: bytesPerRow * planeHeight)),
                    "bytesPerRow": bytesPerRow,
                    "width": CVPixelBufferGetWidthOfPlane(pixelBuffer, i),
                    "height": planeHeight,
                ])
            }
            arguments["formatCode"] = Int(CVPixelBufferGetPixelFormatType(pixelBuffer))
            arguments["planes"] = planes
        } else {
            guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else { return }
            let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
            arguments["bytesPerRow"] = bytesPerRow
            arguments["bytes"] = FlutterStandardTypedData(
                bytes: Data(bytes: baseAddress, count: bytesPerRow * height))
        }
        DispatchQueue.main.async { [weak self] in
            self?.methodChannel?.invokeMethod("imageStreamFrame", arguments: arguments)
        }
    }
}

// MARK: - Capture format

/// The app requested a capture format the camera doesn't offer.
struct CaptureFormatUnavailable: Error, CustomStringConvertible {
    let request: CaptureFormatChooser.Request

    var description: String {
        "The camera has no \(request.width)x\(request.height)"
            + (request.mediaSubType.map { " \($0)" } ?? "") + " format"
    }
}

extension CameraSession {
    /// The plain description of a device format the chooser works with.
    static func candidate(_ format: AVCaptureDevice.Format) -> CaptureFormatChooser.Candidate {
        let dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
        return CaptureFormatChooser.Candidate(
            width: dims.width,
            height: dims.height,
            mediaSubType: CaptureFormatChooser.fourCC(
                CMFormatDescriptionGetMediaSubType(format.formatDescription)),
            frameRateRanges: format.videoSupportedFrameRateRanges.map {
                CaptureFormatChooser.FrameRateRange(min: $0.minFrameRate, max: $0.maxFrameRate)
            })
    }

    /// A device format as the Dart side reads it (`CameraDesktopDeviceFormat`).
    static func formatMap(_ format: AVCaptureDevice.Format) -> [String: Any] {
        let c = candidate(format)
        return [
            "width": Int(c.width),
            "height": Int(c.height),
            "mediaSubType": c.mediaSubType,
            "frameRateRanges": c.frameRateRanges.map { ["min": $0.min, "max": $0.max] },
        ]
    }

    /// The device's active format and frame rates, for the initialize result
    /// (`CameraDesktopCaptureFormat`).
    static func captureInfo(_ device: AVCaptureDevice) -> [String: Any] {
        func rate(_ duration: CMTime) -> Double? {
            duration.isValid && duration.value > 0
                ? Double(duration.timescale) / Double(duration.value) : nil
        }
        var info = formatMap(device.activeFormat)
        info["frameRate"] = rate(device.activeVideoMinFrameDuration)
        info["minFrameRate"] = rate(device.activeVideoMaxFrameDuration)
        return info
    }

    /// Selects the device format and frame rate:
    ///
    /// - With the app's explicit `formatRequest`: the format of exactly that
    ///   size (and media subtype), delivered at its own size. Throws
    ///   `CaptureFormatUnavailable` when the camera has none.
    /// - Otherwise, as in 2.0.0: the smallest landscape format covering the
    ///   session [preset]'s size, scaled to that size.
    ///
    /// The frame rate (the request's, else `MediaSettings.fps`) is set when
    /// one was asked for; see `setFrameRate`. Sets [output]'s pixel format.
    ///
    /// Returns whether the device's configuration lock is held: the caller
    /// releases it after `startRunning`, which would otherwise re-apply the
    /// session preset's format.
    fileprivate func configureCaptureFormat(device: AVCaptureDevice,
                                            output: AVCaptureVideoDataOutput,
                                            preset: AVCaptureSession.Preset) throws -> Bool {
        let formats = device.formats
        let candidates = formats.map(CameraSession.candidate)
        var settings: [String: Any] = [kCVPixelBufferPixelFormatTypeKey as String: pixelFormat]
        let index: Int?
        let frameRate: Double?
        var fixed = false
        if let request = formatRequest {
            guard let i = CaptureFormatChooser.requestedFormat(candidates, request) else {
                throw CaptureFormatUnavailable(request: request)
            }
            index = i
            frameRate = request.frameRate ?? config.requestedFps.map(Double.init)
            fixed = request.fixedFrameRate
        } else {
            let target = DeviceEnumerator.targetDimensions(for: preset)
            index = target.flatMap { CaptureFormatChooser.presetFormat(candidates, target: $0) }
            frameRate = config.requestedFps.map(Double.init)
            if let t = target {
                settings[kCVPixelBufferWidthKey as String] = Int(t.width)
                settings[kCVPixelBufferHeightKey as String] = Int(t.height)
            }
        }
        output.videoSettings = settings

        guard index != nil || frameRate != nil,
              (try? device.lockForConfiguration()) != nil
        else { return false }
        if let i = index {
            if frameRate != nil, device.activeFormat == formats[i],
               let other = formats.first(where: { $0 != formats[i] }) {
                // Setting the active format again does nothing, and some
                // cameras (an iPhone as Continuity Camera) then keep the frame
                // rate they last ran at, ignoring the durations set below.
                // Switching formats makes them take the new rate.
                device.activeFormat = other
            }
            device.activeFormat = formats[i]
        }
        if let rate = frameRate {
            setFrameRate(rate, fixed: fixed, device: device)
        }
        return true
    }

    /// Sets [device]'s frame rate (its configuration lock held) to the
    /// supported rate nearest [requested] (see `CaptureFormatChooser.frameRate`).
    ///
    /// The requested rate is the most the camera runs at: in dim light it may
    /// slow down within the rate's range, to expose longer. With [fixed], or
    /// when the range is a single rate, the rate is held.
    private func setFrameRate(_ requested: Double, fixed: Bool, device: AVCaptureDevice) {
        let ranges = device.activeFormat.videoSupportedFrameRateRanges
        guard let (rate, i) = CaptureFormatChooser.frameRate(
                requested, in: CameraSession.candidate(device.activeFormat).frameRateRanges)
        else { return }
        let range = ranges[i]
        // the range's own durations at its ends (29.97 fps and the like)
        let duration: CMTime
        if abs(range.maxFrameRate - rate) < 0.01 {
            duration = range.minFrameDuration
        } else if abs(range.minFrameRate - rate) < 0.01 {
            duration = range.maxFrameDuration
        } else {
            duration = CMTime(value: 1000, timescale: CMTimeScale((rate * 1000).rounded()))
        }
        device.activeVideoMinFrameDuration = duration
        device.activeVideoMaxFrameDuration = fixed ? duration : range.maxFrameDuration
    }
}

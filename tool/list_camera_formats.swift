// Lists the capture formats of every connected camera (macOS), with the
// encoding AVFoundation reports for each: 420v (built-in cameras), yuvs or
// 2vuy (uncompressed "YUY2" on USB cameras), dmb1 (MJPEG), and so on.
//
//   swift tool/list_camera_formats.swift

import AVFoundation

func fourCC(_ code: FourCharCode) -> String {
    let bytes = [24, 16, 8, 0].map { UInt8((code >> $0) & 0xff) }
    return String(bytes: bytes, encoding: .ascii) ?? String(code)
}

var types: [AVCaptureDevice.DeviceType] = [.builtInWideAngleCamera]
if #available(macOS 14.0, *) {
    types.append(.external)
} else {
    types.append(.externalUnknown)
}
let devices = AVCaptureDevice.DiscoverySession(
    deviceTypes: types, mediaType: .video, position: .unspecified
).devices
if devices.isEmpty { print("No cameras found.") }
for device in devices {
    print("\(device.localizedName) (\(device.uniqueID))")
    for format in device.formats {
        let dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
        let subType = fourCC(CMFormatDescriptionGetMediaSubType(format.formatDescription))
        let rates = format.videoSupportedFrameRateRanges
            .map { r in
                r.minFrameRate == r.maxFrameRate
                    ? String(format: "%.2f", r.maxFrameRate)
                    : String(format: "%.2f-%.2f", r.minFrameRate, r.maxFrameRate)
            }
            .joined(separator: ", ")
        print("  \(subType)  \(dims.width)x\(dims.height)  fps \(rates)")
    }
}
let output = AVCaptureVideoDataOutput()
print("Output pixel formats: \(output.availableVideoPixelFormatTypes.map(fourCC).joined(separator: ", "))")

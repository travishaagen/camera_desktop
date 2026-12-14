import Foundation

/// Chooses a capture device format (`AVCaptureDevice.Format`) and frame rate
/// from plain values, so the choice can be tested without a camera.
enum CaptureFormatChooser {
    struct Candidate: Equatable {
        let width: Int32
        let height: Int32
        /// How the camera encodes frames, as a four-character code (`420v`,
        /// `yuvs`, `dmb1`, ...).
        let mediaSubType: String
        /// The supported frame rate ranges. A range whose ends are equal is a
        /// single rate (USB cameras usually list several).
        let frameRateRanges: [FrameRateRange]

        var maxFrameRate: Double { frameRateRanges.map(\.max).max() ?? 0 }
    }

    struct FrameRateRange: Equatable {
        let min: Double
        let max: Double
    }

    /// An app's explicit format request: a format of exactly this size (and
    /// encoding, when given), optionally at a frame rate.
    struct Request: Equatable {
        let width: Int32
        let height: Int32
        let mediaSubType: String?
        let frameRate: Double?
        /// Holds the rate fixed (the camera may not slow down in dim light).
        let fixedFrameRate: Bool

        init(width: Int32, height: Int32, mediaSubType: String? = nil,
             frameRate: Double? = nil, fixedFrameRate: Bool = false) {
            self.width = width
            self.height = height
            self.mediaSubType = mediaSubType
            self.frameRate = frameRate
            self.fixedFrameRate = fixedFrameRate
        }

        /// Reads the map the Dart side sends, or nil when it is malformed.
        init?(map: [String: Any]) {
            guard let width = map["width"] as? Int, let height = map["height"] as? Int
            else { return nil }
            self.init(width: Int32(width), height: Int32(height),
                      mediaSubType: map["mediaSubType"] as? String,
                      frameRate: (map["frameRate"] as? NSNumber)?.doubleValue,
                      fixedFrameRate: map["fixedFrameRate"] as? Bool ?? false)
        }
    }

    /// The format a resolution preset selects (unchanged from 2.0.0): the
    /// smallest landscape format covering [target], the first in the camera's
    /// own order among formats of that size; nil when none covers it (the
    /// camera then keeps its active format).
    static func presetFormat(_ candidates: [Candidate],
                             target: (width: Int32, height: Int32)) -> Int? {
        let fitting = candidates.indices.filter {
            let c = candidates[$0]
            return c.width >= c.height && c.width >= target.width && c.height >= target.height
        }
        func area(_ i: Int) -> Int64 { Int64(candidates[i].width) * Int64(candidates[i].height) }
        return fitting.min { area($0) < area($1) }
    }

    /// The format an explicit [request] selects: exactly its size (and media
    /// subtype, when given). Among several, the first in the camera's order
    /// that supports the requested frame rate, else the first. Nil when the
    /// camera has no such format.
    static func requestedFormat(_ candidates: [Candidate], _ request: Request) -> Int? {
        let matching = candidates.indices.filter {
            let c = candidates[$0]
            return c.width == request.width && c.height == request.height
                && (request.mediaSubType == nil || c.mediaSubType == request.mediaSubType)
        }
        if let rate = request.frameRate,
           let reaching = matching.first(where: { i in
               candidates[i].frameRateRanges.contains { $0.contains(rate) }
           }) {
            return reaching
        }
        return matching.first
    }

    /// The supported rate to use for a [requested] one, and the index of its
    /// range in [ranges]: the requested rate when a range contains it, else
    /// the highest supported rate below it, else (when it is below every
    /// range) the lowest supported rate. Nil when there are no ranges.
    static func frameRate(_ requested: Double,
                          in ranges: [FrameRateRange]) -> (rate: Double, range: Int)? {
        if let i = ranges.firstIndex(where: { $0.contains(requested) }) {
            return (min(max(requested, ranges[i].min), ranges[i].max), i)
        }
        let below = ranges.indices.filter { ranges[$0].max < requested }
        if let i = below.max(by: { ranges[$0].max < ranges[$1].max }) {
            return (ranges[i].max, i)
        }
        if let i = ranges.indices.min(by: { ranges[$0].min < ranges[$1].min }) {
            return (ranges[i].min, i)
        }
        return nil
    }

    /// The four-character code of a media subtype or pixel format, such as
    /// `420v` or `dmb1`.
    static func fourCC(_ code: UInt32) -> String {
        let bytes = [24, 16, 8, 0].map { UInt8((code >> UInt32($0)) & 0xff) }
        if bytes.allSatisfy({ $0 >= 0x20 && $0 < 0x7f }),
           let s = String(bytes: bytes, encoding: .ascii) {
            return s
        }
        return String(code)
    }
}

extension CaptureFormatChooser.FrameRateRange {
    /// Whether [rate] lies in the range, allowing for rounding (29.97 and the
    /// like).
    func contains(_ rate: Double) -> Bool {
        rate >= min - 0.01 && rate <= max + 0.01
    }
}

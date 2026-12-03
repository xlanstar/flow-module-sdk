public import CoreVideo
import FlowModuleABI

// Media descriptions, as flow_module.h's structs carry them. H.273 code points stay numbers: the ABI passes them as is.

/// `value / timescale` seconds; `timescale` is positive. `nil` where the ABI has none.
public struct MediaTime: Sendable, Hashable {
    public var value: Int64
    public var timescale: Int32

    public init(value: Int64, timescale: Int32) {
        precondition(timescale > 0, "MediaTime needs a positive timescale")
        self.value = value
        self.timescale = timescale
    }

    public static let zero = MediaTime(value: 0, timescale: 1)

    public var seconds: Double { Double(value) / Double(timescale) }
}

public struct PixelSize: Sendable, Hashable {
    public var width: Int
    public var height: Int

    public init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }
}

public struct PixelRect: Sendable, Hashable {
    public var x: Int
    public var y: Int
    public var width: Int
    public var height: Int

    public init(x: Int, y: Int, width: Int, height: Int) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }
}

/// A ratio such as a frame rate (frames per second) or a pixel aspect ratio.
public struct Rational: Sendable, Hashable {
    public var numerator: Int32
    public var denominator: Int32

    public init(_ numerator: Int32, _ denominator: Int32) {
        self.numerator = numerator
        self.denominator = denominator
    }

    public static let one = Rational(1, 1)
}

public enum ColorRange: Sendable, Hashable {
    case limited
    case full
}

/// Color signaling as ITU-T H.273 code points; 2 means unspecified.
public struct ColorInfo: Sendable, Hashable {
    public var primaries: UInt8
    public var transfer: UInt8
    public var matrix: UInt8
    public var range: ColorRange
    /// H.273 Chroma420SampleLocType; `nil` if unspecified.
    public var chromaLocation: UInt8?

    public init(primaries: UInt8 = 2, transfer: UInt8 = 2, matrix: UInt8 = 2, range: ColorRange = .limited, chromaLocation: UInt8? = nil) {
        self.primaries = primaries
        self.transfer = transfer
        self.matrix = matrix
        self.range = range
        self.chromaLocation = chromaLocation
    }
}

/// How the stored picture is shown.
public struct FrameGeometry: Sendable, Hashable {
    /// Clockwise degrees: 0, 90, 180, or 270, applied after `mirrored`.
    public var rotation: Int
    /// Horizontal flip of the stored picture.
    public var mirrored: Bool
    /// Displayed width of one stored pixel ÷ its height.
    public var pixelAspectRatio: Rational

    public init(rotation: Int = 0, mirrored: Bool = false, pixelAspectRatio: Rational = .one) {
        self.rotation = rotation
        self.mirrored = mirrored
        self.pixelAspectRatio = pixelAspectRatio
    }
}

/// SMPTE ST 2086 mastering display and CTA-861.3 content light level.
public struct HDRMetadata: Sendable, Hashable {
    /// Red, green, and blue primaries, then the white point, as CIE 1931 x, y; empty if not signaled.
    public var displayPrimaries: [SIMD2<Double>]
    /// cd/m²; `nil` if not signaled.
    public var displayLuminance: ClosedRange<Double>?
    /// cd/m²; 0 if unknown.
    public var maxCLL: Int
    public var maxFALL: Int

    public init(displayPrimaries: [SIMD2<Double>] = [], displayLuminance: ClosedRange<Double>? = nil, maxCLL: Int = 0, maxFALL: Int = 0) {
        self.displayPrimaries = displayPrimaries
        self.displayLuminance = displayLuminance
        self.maxCLL = maxCLL
        self.maxFALL = maxFALL
    }
}

public enum ChromaFormat: Sendable, Hashable {
    case monochrome
    /// log2 of luma samples per chroma sample: 4:2:0 is 1, 1.
    case subsampled(log2Horizontal: Int, log2Vertical: Int)

    public static let yuv420 = ChromaFormat.subsampled(log2Horizontal: 1, log2Vertical: 1)
    public static let yuv422 = ChromaFormat.subsampled(log2Horizontal: 1, log2Vertical: 0)
    public static let yuv444 = ChromaFormat.subsampled(log2Horizontal: 0, log2Vertical: 0)
}

/// Compressed video stream parameters.
public struct VideoFormat: Sendable, Hashable {
    /// FFmpeg codec name, e.g. `hevc`.
    public var codec: String
    /// Container's FourCC for the codec.
    public var codecTag: UInt32?
    /// As the bitstream signals it (H.264 profile_idc, HEVC general_profile_idc, VP9 profile).
    public var profile: Int?
    public var level: Int?
    /// Luma bit depth.
    public var bitDepth: Int
    public var chromaFormat: ChromaFormat?
    public var chromaBitDepth: Int?
    /// Picture size after cropping, in stored orientation.
    public var size: PixelSize
    public var color: ColorInfo
    public var hdr: HDRMetadata?
    public var geometry: FrameGeometry
    /// Nominal frames per second; `nil` if unknown or variable.
    public var frameRate: Rational?
    /// H.264 max_num_reorder_frames, HEVC sps_max_num_reorder_pics.
    public var reorderDepth: Int?
    /// Codec configuration record: avcC, hvcC, av1C; for VP9 the vpcC box payload.
    public var extradata: [UInt8]

    public init(
        codec: String,
        codecTag: UInt32? = nil,
        profile: Int? = nil,
        level: Int? = nil,
        bitDepth: Int = 8,
        chromaFormat: ChromaFormat? = .yuv420,
        chromaBitDepth: Int? = nil,
        size: PixelSize,
        color: ColorInfo = ColorInfo(),
        hdr: HDRMetadata? = nil,
        geometry: FrameGeometry = FrameGeometry(),
        frameRate: Rational? = nil,
        reorderDepth: Int? = nil,
        extradata: [UInt8] = []
    ) {
        self.codec = codec
        self.codecTag = codecTag
        self.profile = profile
        self.level = level
        self.bitDepth = bitDepth
        self.chromaFormat = chromaFormat
        self.chromaBitDepth = chromaBitDepth
        self.size = size
        self.color = color
        self.hdr = hdr
        self.geometry = geometry
        self.frameRate = frameRate
        self.reorderDepth = reorderDepth
        self.extradata = extradata
    }
}

/// Compressed audio stream parameters.
public struct AudioFormat: Sendable, Hashable {
    public var codec: String
    public var codecTag: UInt32?
    public var sampleRate: Int
    public var channelCount: Int
    /// Speaker positions, bit n FFmpeg's AVChannel n, channels in bit order; `nil` if unknown.
    public var channelMask: UInt64?
    /// Bytes per coded block (FFmpeg's block_align).
    public var blockAlign: Int?
    /// AudioSpecificConfig, magic cookie.
    public var extradata: [UInt8]

    public init(
        codec: String,
        codecTag: UInt32? = nil,
        sampleRate: Int,
        channelCount: Int,
        channelMask: UInt64? = nil,
        blockAlign: Int? = nil,
        extradata: [UInt8] = []
    ) {
        self.codec = codec
        self.codecTag = codecTag
        self.sampleRate = sampleRate
        self.channelCount = channelCount
        self.channelMask = channelMask
        self.blockAlign = blockAlign
        self.extradata = extradata
    }
}

public struct SubtitleFormat: Sendable, Hashable {
    public var codec: String
    public var codecTag: UInt32?
    /// Canvas of bitmap subtitles or the text box of timed text.
    public var size: PixelSize?
    /// tx3g sample description, ASS header, VobSub palette.
    public var extradata: [UInt8]

    public init(codec: String, codecTag: UInt32? = nil, size: PixelSize? = nil, extradata: [UInt8] = []) {
        self.codec = codec
        self.codecTag = codecTag
        self.size = size
        self.extradata = extradata
    }
}

/// One stream of a container.
public struct Track: Sendable, Hashable {
    public enum Format: Sendable, Hashable {
        case video(VideoFormat)
        case audio(AudioFormat)
        case subtitle(SubtitleFormat)
        case other
    }

    /// Matches `Packet.trackIndex`.
    public var index: Int
    public var format: Format
    public var duration: MediaTime?
    public var isDefault: Bool
    /// BCP 47 or ISO 639 code from the container.
    public var language: String?
    public var title: String?

    public init(index: Int, format: Format, duration: MediaTime? = nil, isDefault: Bool = false, language: String? = nil, title: String? = nil) {
        self.index = index
        self.format = format
        self.duration = duration
        self.isDefault = isDefault
        self.language = language
        self.title = title
    }
}

/// A file embedded in the container, e.g. a font for subtitles.
public struct Attachment: Sendable, Hashable {
    public var name: String
    public var mimeType: String?
    public var data: [UInt8]

    public init(name: String, mimeType: String? = nil, data: [UInt8]) {
        self.name = name
        self.mimeType = mimeType
        self.data = data
    }
}

/// Decoded audio: interleaved native-endian Float32 samples.
public struct PCMFormat: Sendable, Hashable {
    public var sampleRate: Int
    public var channelCount: Int
    /// For passthrough, the FFmpeg codec name of the IEC 61937 bursts the samples carry; `nil` for decoded audio.
    public var passthrough: String?

    public init(sampleRate: Int, channelCount: Int, passthrough: String? = nil) {
        self.sampleRate = sampleRate
        self.channelCount = channelCount
        self.passthrough = passthrough
    }
}

/// Decoded Y'CbCr layouts in IOSurface-backed CVPixelBuffers, named by the CoreVideo type of the video range
/// (`FLOW_PIXEL_FORMAT_*`). Samples wider than 8 bits are 16-bit little-endian.
public struct VideoPixelFormat: RawRepresentable, Sendable, Hashable {
    public var rawValue: OSType

    public init(rawValue: OSType) {
        self.rawValue = rawValue
    }

    /// 8-bit 4:2:0, Y' plane and interleaved CbCr plane.
    public static let nv12 = VideoPixelFormat(rawValue: FLOW_PIXEL_FORMAT_NV12)
    /// 10-bit 4:2:0, bi-planar, in the high bits.
    public static let p010 = VideoPixelFormat(rawValue: FLOW_PIXEL_FORMAT_P010)
    public static let nv16 = VideoPixelFormat(rawValue: FLOW_PIXEL_FORMAT_NV16)
    public static let p210 = VideoPixelFormat(rawValue: FLOW_PIXEL_FORMAT_P210)
    public static let nv24 = VideoPixelFormat(rawValue: FLOW_PIXEL_FORMAT_NV24)
    public static let p410 = VideoPixelFormat(rawValue: FLOW_PIXEL_FORMAT_P410)
    /// 8-bit luma only; chroma is neutral.
    public static let gray = VideoPixelFormat(rawValue: FLOW_PIXEL_FORMAT_GRAY)
    public static let gray10 = VideoPixelFormat(rawValue: FLOW_PIXEL_FORMAT_GRAY10)
    /// 8-bit 4:2:0, Y', Cb, and Cr planes, FFmpeg's yuv420p.
    public static let yuv420p = VideoPixelFormat(rawValue: FLOW_PIXEL_FORMAT_YUV420P)
    public static let yuv422p = VideoPixelFormat(rawValue: FLOW_PIXEL_FORMAT_YUV422P)
    public static let yuv444p = VideoPixelFormat(rawValue: FLOW_PIXEL_FORMAT_YUV444P)
    /// 10-bit 4:2:0, three planes, in the low bits, FFmpeg's yuv420p10le.
    public static let yuv420p10 = VideoPixelFormat(rawValue: FLOW_PIXEL_FORMAT_YUV420P10)
    public static let yuv422p10 = VideoPixelFormat(rawValue: FLOW_PIXEL_FORMAT_YUV422P10)
    public static let yuv444p10 = VideoPixelFormat(rawValue: FLOW_PIXEL_FORMAT_YUV444P10)

    /// The CoreVideo type of a full-range frame's buffer: CoreVideo's full-range type where one exists.
    public var fullRangeType: OSType {
        switch self {
        case .nv12: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        case .p010: kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
        case .nv16: kCVPixelFormatType_422YpCbCr8BiPlanarFullRange
        case .p210: kCVPixelFormatType_422YpCbCr10BiPlanarFullRange
        case .nv24: kCVPixelFormatType_444YpCbCr8BiPlanarFullRange
        case .p410: kCVPixelFormatType_444YpCbCr10BiPlanarFullRange
        case .yuv420p: kCVPixelFormatType_420YpCbCr8PlanarFullRange
        default: rawValue
        }
    }
}

/// How a decoder factory handles a format; `.hardware` is preferred over `.software`.
public enum DecoderSupport: Sendable, Hashable {
    /// `reason`: a short English phrase for logs, e.g. `"12-bit is not supported"`.
    case none(reason: String)
    case software
    case hardware
}

/// Confidence that a demuxer handles a source; higher wins.
public struct ProbeScore: RawRepresentable, Sendable, Hashable, Comparable {
    public var rawValue: Int

    public init(rawValue: Int) {
        self.rawValue = rawValue
    }

    public static let unsupported = ProbeScore(rawValue: Int(FLOW_PROBE_UNSUPPORTED))
    /// Matched by file extension only.
    public static let fileExtension = ProbeScore(rawValue: Int(FLOW_PROBE_FILE_EXTENSION))
    /// Matched by content signature.
    public static let certain = ProbeScore(rawValue: Int(FLOW_PROBE_CERTAIN))

    public static func < (lhs: ProbeScore, rhs: ProbeScore) -> Bool { lhs.rawValue < rhs.rawValue }
}

public enum SeekMode: Sendable, Hashable {
    /// The keyframe at or before the target.
    case keyframe
    /// Flow trims to the target itself; the demuxer seeks as for `.keyframe`.
    case exact
}

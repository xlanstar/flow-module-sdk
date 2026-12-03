package import FlowModuleABI

// Media descriptions between the SDK's types and flow_module.h's structs, both ways: FlowModuleSDKTesting converts what
// a module wrote back. Values outside the ABI read as unknown, never trap.

extension ColorInfo {
    package init(primaries: UInt8, transfer: UInt8, matrix: UInt8, range: UInt8, chromaLocation: UInt8) {
        self.init(
            primaries: primaries,
            transfer: transfer,
            matrix: matrix,
            range: Int32(range) == FLOW_COLOR_RANGE_FULL ? .full : .limited,
            chromaLocation: Int32(chromaLocation) == FLOW_CHROMA_LOCATION_UNSPECIFIED ? nil : chromaLocation
        )
    }

    package var abiRange: UInt8 { UInt8(range == .full ? FLOW_COLOR_RANGE_FULL : FLOW_COLOR_RANGE_LIMITED) }
    package var abiChromaLocation: UInt8 { chromaLocation ?? UInt8(FLOW_CHROMA_LOCATION_UNSPECIFIED) }
}

extension FrameGeometry {
    package init(rotation: Int32, mirrored: UInt8, pixelAspectNumerator: Int32, pixelAspectDenominator: Int32) {
        self.init(
            rotation: Int(rotation),
            mirrored: mirrored != 0,
            pixelAspectRatio: pixelAspectNumerator > 0 && pixelAspectDenominator > 0 ? Rational(pixelAspectNumerator, pixelAspectDenominator) : .one
        )
    }
}

extension HDRMetadata {
    package init(_ hdr: FlowHDRMetadata) {
        let primaries = withUnsafeBytes(of: hdr.display_primaries) { Array($0.bindMemory(to: Double.self)) }
        let low = hdr.display_luminance_min, high = hdr.display_luminance_max
        self.init(
            displayPrimaries: primaries.allSatisfy { $0 == 0 } ? [] : stride(from: 0, to: 8, by: 2).map { SIMD2(primaries[$0], primaries[$0 + 1]) },
            displayLuminance: (low == 0 && high == 0) || !(low <= high) ? nil : low...high,
            maxCLL: Int(max(hdr.max_cll, 0)),
            maxFALL: Int(max(hdr.max_fall, 0))
        )
    }
}

extension FlowHDRMetadata {
    package init(_ hdr: HDRMetadata) {
        self = .empty()
        max_cll = Int32(clamping: hdr.maxCLL)
        max_fall = Int32(clamping: hdr.maxFALL)
        if hdr.displayPrimaries.count == 4 {
            let values = hdr.displayPrimaries.flatMap { [$0.x, $0.y] }
            withUnsafeMutableBytes(of: &display_primaries) { bytes in
                for (index, value) in values.enumerated() {
                    bytes.storeBytes(of: value, toByteOffset: index * MemoryLayout<Double>.stride, as: Double.self)
                }
            }
        }
        display_luminance_min = hdr.displayLuminance?.lowerBound ?? 0
        display_luminance_max = hdr.displayLuminance?.upperBound ?? 0
    }
}

private func bytes(_ pointer: UnsafePointer<UInt8>?, _ count: UInt64) -> [UInt8] {
    guard let pointer, count > 0 else { return [] }
    return Array(UnsafeBufferPointer(start: pointer, count: Int(clamping: count)))
}

// MARK: From the ABI

extension VideoFormat {
    package init(_ format: FlowVideoFormat) {
        let chroma: ChromaFormat? = switch Int32(format.chroma_format) {
        case FLOW_CHROMA_MONOCHROME: .monochrome
        case FLOW_CHROMA_SUBSAMPLED:
            .subsampled(log2Horizontal: Int(format.chroma_log2_horizontal), log2Vertical: Int(format.chroma_log2_vertical))
        default: nil
        }
        let rate = format.frame_rate_numerator > 0 && format.frame_rate_denominator > 0
        self.init(
            codec: format.codec.string,
            codecTag: format.codec_tag == 0 ? nil : format.codec_tag,
            profile: format.profile >= 0 ? Int(format.profile) : nil,
            level: format.level >= 0 ? Int(format.level) : nil,
            bitDepth: Int(format.bit_depth),
            chromaFormat: chroma,
            chromaBitDepth: format.chroma_bit_depth > 0 ? Int(format.chroma_bit_depth) : nil,
            size: PixelSize(width: Int(format.width), height: Int(format.height)),
            color: ColorInfo(
                primaries: format.color_primaries, transfer: format.color_transfer, matrix: format.color_matrix,
                range: format.color_range, chromaLocation: format.chroma_location
            ),
            hdr: format.hdr.map { HDRMetadata(FlowHDRMetadata(reading: $0)) },
            geometry: FrameGeometry(
                rotation: format.rotation, mirrored: format.mirrored,
                pixelAspectNumerator: format.pixel_aspect_numerator, pixelAspectDenominator: format.pixel_aspect_denominator
            ),
            frameRate: rate ? Rational(format.frame_rate_numerator, format.frame_rate_denominator) : nil,
            reorderDepth: format.reorder_depth >= 0 ? Int(format.reorder_depth) : nil,
            extradata: bytes(format.extradata, format.extradata_size)
        )
    }
}

extension AudioFormat {
    package init(_ format: FlowAudioFormat) {
        self.init(
            codec: format.codec.string,
            codecTag: format.codec_tag == 0 ? nil : format.codec_tag,
            sampleRate: Int(format.sample_rate),
            channelCount: Int(max(format.channel_count, 0)),
            channelMask: format.channel_mask == 0 ? nil : format.channel_mask,
            blockAlign: format.block_align > 0 ? Int(format.block_align) : nil,
            extradata: bytes(format.extradata, format.extradata_size)
        )
    }
}

extension SubtitleFormat {
    package init(_ format: FlowSubtitleFormat) {
        self.init(
            codec: format.codec.string,
            codecTag: format.codec_tag == 0 ? nil : format.codec_tag,
            size: format.width > 0 && format.height > 0 ? PixelSize(width: Int(format.width), height: Int(format.height)) : nil,
            extradata: bytes(format.extradata, format.extradata_size)
        )
    }
}

extension PCMFormat {
    package init(_ format: FlowPCMFormat) {
        self.init(
            sampleRate: Int(format.sample_rate),
            channelCount: Int(format.channel_count),
            passthrough: format.passthrough.optionalString
        )
    }
}

extension Track {
    /// `nil` for a track whose kind lacks its format.
    package init?(_ track: FlowTrack) {
        let format: Format
        switch Int32(track.kind) {
        case FLOW_TRACK_VIDEO:
            guard let video = track.video else { return nil }
            format = .video(VideoFormat(FlowVideoFormat(reading: video)))
        case FLOW_TRACK_AUDIO:
            guard let audio = track.audio else { return nil }
            format = .audio(AudioFormat(FlowAudioFormat(reading: audio)))
        case FLOW_TRACK_SUBTITLE:
            guard let subtitle = track.subtitle else { return nil }
            format = .subtitle(SubtitleFormat(FlowSubtitleFormat(reading: subtitle)))
        default:
            format = .other
        }
        self.init(
            index: Int(track.index),
            format: format,
            duration: track.duration.mediaTime,
            isDefault: track.is_default != 0,
            language: track.language.optionalString,
            title: track.title.optionalString
        )
    }
}

extension Attachment {
    package init(_ attachment: FlowAttachment) {
        self.init(
            name: attachment.name.string,
            mimeType: attachment.mime_type.optionalString,
            data: bytes(attachment.data, attachment.data_size)
        )
    }
}

// MARK: To the ABI, valid while the arena lives

extension ABIArena {
    package func videoFormat(_ format: VideoFormat) -> UnsafePointer<FlowVideoFormat> {
        var flow = FlowVideoFormat.empty()
        flow.codec_tag = format.codecTag ?? 0
        flow.codec = str(format.codec)
        flow.profile = Int32(clamping: format.profile ?? -1)
        flow.level = Int32(clamping: format.level ?? -1)
        flow.bit_depth = Int32(clamping: format.bitDepth)
        flow.chroma_bit_depth = Int32(clamping: format.chromaBitDepth ?? 0)
        flow.width = Int32(clamping: format.size.width)
        flow.height = Int32(clamping: format.size.height)
        flow.rotation = Int32(clamping: format.geometry.rotation)
        flow.mirrored = format.geometry.mirrored ? 1 : 0
        flow.pixel_aspect_numerator = format.geometry.pixelAspectRatio.numerator
        flow.pixel_aspect_denominator = format.geometry.pixelAspectRatio.denominator
        flow.frame_rate_numerator = format.frameRate?.numerator ?? 0
        flow.frame_rate_denominator = format.frameRate?.denominator ?? 0
        flow.reorder_depth = Int32(clamping: format.reorderDepth ?? -1)
        switch format.chromaFormat {
        case nil:
            flow.chroma_format = UInt8(FLOW_CHROMA_UNKNOWN)
        case .monochrome:
            flow.chroma_format = UInt8(FLOW_CHROMA_MONOCHROME)
        case .subsampled(let horizontal, let vertical):
            flow.chroma_format = UInt8(FLOW_CHROMA_SUBSAMPLED)
            flow.chroma_log2_horizontal = UInt8(clamping: horizontal)
            flow.chroma_log2_vertical = UInt8(clamping: vertical)
        }
        flow.color_primaries = format.color.primaries
        flow.color_transfer = format.color.transfer
        flow.color_matrix = format.color.matrix
        flow.color_range = format.color.abiRange
        flow.chroma_location = format.color.abiChromaLocation
        flow.hdr = format.hdr.map { copy(FlowHDRMetadata($0)) }
        flow.extradata = copy(format.extradata)
        flow.extradata_size = UInt64(format.extradata.count)
        return copy(flow)
    }

    package func audioFormat(_ format: AudioFormat) -> UnsafePointer<FlowAudioFormat> {
        var flow = FlowAudioFormat.empty()
        flow.codec_tag = format.codecTag ?? 0
        flow.codec = str(format.codec)
        flow.sample_rate = Int32(clamping: format.sampleRate)
        flow.channel_count = Int32(clamping: format.channelCount)
        flow.channel_mask = format.channelMask ?? 0
        flow.block_align = Int32(clamping: format.blockAlign ?? 0)
        flow.extradata = copy(format.extradata)
        flow.extradata_size = UInt64(format.extradata.count)
        return copy(flow)
    }

    package func subtitleFormat(_ format: SubtitleFormat) -> UnsafePointer<FlowSubtitleFormat> {
        var flow = FlowSubtitleFormat.empty()
        flow.codec_tag = format.codecTag ?? 0
        flow.codec = str(format.codec)
        flow.width = Int32(clamping: format.size?.width ?? 0)
        flow.height = Int32(clamping: format.size?.height ?? 0)
        flow.extradata = copy(format.extradata)
        flow.extradata_size = UInt64(format.extradata.count)
        return copy(flow)
    }

    package func pcmFormat(_ format: PCMFormat) -> FlowPCMFormat {
        var flow = FlowPCMFormat.empty()
        flow.sample_rate = Int32(clamping: format.sampleRate)
        flow.channel_count = Int32(clamping: format.channelCount)
        flow.passthrough = str(format.passthrough)
        return flow
    }

    package func track(_ track: Track) -> FlowTrack {
        var flow = FlowTrack.empty()
        flow.index = Int32(clamping: track.index)
        switch track.format {
        case .video(let format):
            flow.kind = Int32(FLOW_TRACK_VIDEO)
            flow.video = videoFormat(format)
        case .audio(let format):
            flow.kind = Int32(FLOW_TRACK_AUDIO)
            flow.audio = audioFormat(format)
        case .subtitle(let format):
            flow.kind = Int32(FLOW_TRACK_SUBTITLE)
            flow.subtitle = subtitleFormat(format)
        case .other:
            flow.kind = Int32(FLOW_TRACK_OTHER)
        }
        flow.is_default = track.isDefault ? 1 : 0
        flow.duration = FlowTime(track.duration)
        flow.language = str(track.language)
        flow.title = str(track.title)
        return flow
    }

    package func attachment(_ attachment: Attachment) -> FlowAttachment {
        var flow = FlowAttachment.empty()
        flow.name = str(attachment.name)
        flow.mime_type = str(attachment.mimeType)
        flow.data = copy(attachment.data)
        flow.data_size = UInt64(attachment.data.count)
        return flow
    }
}

public import CoreVideo
package import FlowModuleABI

/// Bounds of the video decoder contract.
public enum VideoDecoderLimits {
    /// Largest `VideoDecoder.outputDelay`; Flow refuses a decoder that delays more.
    public static let maxOutputDelay = Int(FLOW_VIDEO_DECODER_MAX_OUTPUT_DELAY)
}

/// A decoded picture.
public struct VideoFrame {
    /// IOSurface-backed, in the decoder's `outputFormat` (its full-range type for full-range frames). Flow retains it.
    public var pixelBuffer: CVPixelBuffer
    public var pts: MediaTime
    public var duration: MediaTime?
    public var color: ColorInfo
    public var geometry: FrameGeometry
    /// The packet's.
    public var generation: UInt32

    public init(
        pixelBuffer: CVPixelBuffer,
        pts: MediaTime,
        duration: MediaTime? = nil,
        color: ColorInfo = ColorInfo(),
        geometry: FrameGeometry = FrameGeometry(),
        generation: UInt32
    ) {
        self.pixelBuffer = pixelBuffer
        self.pts = pts
        self.duration = duration
        self.color = color
        self.geometry = geometry
        self.generation = generation
    }
}

/// What `VideoDecoderFactory.make` takes.
public struct VideoDecoderConfiguration: Sendable, Hashable {
    public var format: VideoFormat
    /// What the display samples; the decoder outputs its preferred one of them.
    public var accepting: Set<VideoPixelFormat>
    /// Most pushed frames Flow holds at once; a decoder with a bounded pool needs them plus its own references.
    public var heldFrames: Int
    /// For frames nobody waits on in real time (thumbnails): decode at a lower priority where possible.
    public var background: Bool

    public init(format: VideoFormat, accepting: Set<VideoPixelFormat>, heldFrames: Int, background: Bool = false) {
        self.format = format
        self.accepting = accepting
        self.heldFrames = heldFrames
        self.background = background
    }
}

/// Where a video decoder pushes frames, from Flow; never blocks. Valid until the decoder is released.
public struct FrameSink: @unchecked Sendable {
    // @unchecked Sendable: Flow's sink takes frames from the decode thread or the decoder's callback.
    private let vtable: FlowFrameSink

    package init(_ vtable: FlowFrameSink) {
        self.vtable = vtable
    }

    /// Video decode thread or the decoder's callback, one at a time, in increasing PTS order.
    public func push(_ frame: VideoFrame) {
        var flow = FlowVideoFrame.empty()
        flow.generation = frame.generation
        flow.pixel_buffer = Unmanaged.passUnretained(frame.pixelBuffer)
        flow.pts = FlowTime(frame.pts)
        flow.duration = FlowTime(frame.duration)
        flow.rotation = Int32(clamping: frame.geometry.rotation)
        flow.pixel_aspect_numerator = frame.geometry.pixelAspectRatio.numerator
        flow.pixel_aspect_denominator = frame.geometry.pixelAspectRatio.denominator
        flow.color_primaries = frame.color.primaries
        flow.color_transfer = frame.color.transfer
        flow.color_matrix = frame.color.matrix
        flow.color_range = frame.color.abiRange
        flow.chroma_location = frame.color.abiChromaLocation
        flow.mirrored = frame.geometry.mirrored ? 1 : 0
        withExtendedLifetime(frame.pixelBuffer) { vtable.push?(vtable.ctx, &flow) }
    }

    /// Decoder's callback, after `framesInFlight` dropped without a `push` in the same callback, so Flow can resume
    /// decoding. Extra calls are harmless.
    public func framesInFlightDidDecrease() {
        vtable.frames_in_flight_did_decrease?(vtable.ctx)
    }
}

/// Makes video decoders for the formats it supports.
public protocol VideoDecoderFactory: Sendable {
    associatedtype Product: VideoDecoder
    var id: String { get }
    /// `.none` also when none of the layouts the decoder can output for `format` is in `accepting`.
    func support(for format: VideoFormat, accepting: Set<VideoPixelFormat>) -> DecoderSupport
    /// Control plane. Throw to fall back to the next factory.
    func make(_ configuration: VideoDecoderConfiguration, sink: FrameSink) throws -> Product
}

/// Every method runs on the Video decode thread. Frames are IOSurface-backed in `outputFormat`, with their color filled
/// in and not converted, in increasing PTS order, with the packet's generation; a discardable packet yields no frame.
public protocol VideoDecoder: AnyObject {
    /// Stable: the layout of every frame, one of `VideoDecoderConfiguration.accepting`.
    var outputFormat: VideoPixelFormat { get }
    /// Stable: `false` if the decoder converts its native layout to `outputFormat`.
    var outputIsNative: Bool { get }
    /// Packets accepted without a frame, drop, or error back yet; 0 after `drain` and `flush`. Cheap (an atomic load).
    var framesInFlight: Int { get }
    /// Stable: most frames kept after a call returns besides those in flight; at most `VideoDecoderLimits.maxOutputDelay`.
    var outputDelay: Int { get }
    /// May return before the frame is out. Throw only when decoding cannot go on (skip corrupt packets); throw
    /// `ModuleError` with `.resetRequired` if the decoder recovered but lost its reference frames.
    func decode(_ packet: Packet) throws
    /// At end of stream: pushes every pending frame before returning.
    func drain() throws
    /// Drops pending frames and state, keeps resources; no frame may be pushed after it returns.
    func flush()
}

extension VideoDecoder {
    public var outputIsNative: Bool { true }
    /// For decoders that push every frame before `decode` returns.
    public var framesInFlight: Int { 0 }
}

// MARK: Bridges

/// A video decoder as the FlowVideoDecoder Flow calls; `ctx` holds it until `destroy`.
class VideoDecoderBridge {
    let host: ModuleHost

    init(host: ModuleHost) {
        self.host = host
    }

    func outputFormat() -> VideoPixelFormat { preconditionFailure("abstract") }
    func outputIsNative() -> Bool { preconditionFailure("abstract") }
    func framesInFlight() -> Int { preconditionFailure("abstract") }
    func outputDelay() -> Int { preconditionFailure("abstract") }
    func decode(_ packet: Packet) throws { preconditionFailure("abstract") }
    func drain() throws { preconditionFailure("abstract") }
    func flush() { preconditionFailure("abstract") }

    static func vtable(_ decoder: some VideoDecoder, host: ModuleHost) -> FlowVideoDecoder {
        var flow = FlowVideoDecoder.empty()
        flow.ctx = Unmanaged.passRetained(TypedVideoDecoderBridge(decoder, host: host) as VideoDecoderBridge).toOpaque()
        flow.output_format = { ctx in contextObject(ctx, as: VideoDecoderBridge.self).outputFormat().rawValue }
        flow.output_is_native = { ctx in contextObject(ctx, as: VideoDecoderBridge.self).outputIsNative() ? 1 : 0 }
        flow.frames_in_flight = { ctx in Int32(clamping: contextObject(ctx, as: VideoDecoderBridge.self).framesInFlight()) }
        flow.output_delay = { ctx in Int32(clamping: contextObject(ctx, as: VideoDecoderBridge.self).outputDelay()) }
        flow.decode = { ctx, packet, failure in
            let bridge = contextObject(ctx, as: VideoDecoderBridge.self)
            guard let packet else { return bridge.host.fail(failure, ModuleError(.failed, "no packet")) }
            do {
                try bridge.decode(Packet(FlowPacket(reading: packet), host: bridge.host))
                return FLOW_OK
            } catch {
                return bridge.host.fail(failure, error)
            }
        }
        flow.drain = { ctx, failure in
            let bridge = contextObject(ctx, as: VideoDecoderBridge.self)
            do {
                try bridge.drain()
                return FLOW_OK
            } catch {
                return bridge.host.fail(failure, error)
            }
        }
        flow.flush = { ctx in contextObject(ctx, as: VideoDecoderBridge.self).flush() }
        flow.destroy = releaseContext
        return flow
    }
}

private final class TypedVideoDecoderBridge<Product: VideoDecoder>: VideoDecoderBridge {
    let decoder: Product

    init(_ decoder: Product, host: ModuleHost) {
        self.decoder = decoder
        super.init(host: host)
    }

    override func outputFormat() -> VideoPixelFormat { decoder.outputFormat }
    override func outputIsNative() -> Bool { decoder.outputIsNative }
    override func framesInFlight() -> Int { decoder.framesInFlight }
    override func outputDelay() -> Int { decoder.outputDelay }
    override func decode(_ packet: Packet) throws { try decoder.decode(packet) }
    override func drain() throws { try decoder.drain() }
    override func flush() { decoder.flush() }
}

/// The `accepting` list of `support` and `make`.
private func pixelFormats(_ list: UnsafePointer<UInt32>?, _ count: UInt32) -> Set<VideoPixelFormat> {
    Set(UnsafeBufferPointer(start: list, count: list == nil ? 0 : Int(count)).map(VideoPixelFormat.init(rawValue:)))
}

extension DecoderSupport {
    /// FLOW_SUPPORT_*, with the reason set in `reason` for `.none`.
    func report(into reason: UnsafeMutablePointer<FlowError>?, host: ModuleHost) -> Int32 {
        switch self {
        case .hardware: return FLOW_SUPPORT_HARDWARE
        case .software: return FLOW_SUPPORT_SOFTWARE
        case .none(let message):
            host.setError(reason, message)
            return FLOW_SUPPORT_NONE
        }
    }
}

/// A video decoder factory as the FlowVideoDecoderFactory Flow calls; `ctx` holds it until `destroy`.
class VideoDecoderFactoryBridge {
    let host: ModuleHost

    init(host: ModuleHost) {
        self.host = host
    }

    func support(for format: VideoFormat, accepting: Set<VideoPixelFormat>) -> DecoderSupport { preconditionFailure("abstract") }
    func make(_ configuration: VideoDecoderConfiguration, sink: FrameSink) throws -> FlowVideoDecoder { preconditionFailure("abstract") }

    static func vtable(_ factory: some VideoDecoderFactory, host: ModuleHost) -> FlowVideoDecoderFactory {
        var flow = FlowVideoDecoderFactory.empty()
        flow.ctx = Unmanaged.passRetained(TypedVideoDecoderFactoryBridge(factory, host: host) as VideoDecoderFactoryBridge).toOpaque()
        flow.support = { ctx, format, accepting, count, reason in
            let bridge = contextObject(ctx, as: VideoDecoderFactoryBridge.self)
            guard let format else { return DecoderSupport.none(reason: "no format").report(into: reason, host: bridge.host) }
            let support = bridge.support(for: VideoFormat(FlowVideoFormat(reading: format)), accepting: pixelFormats(accepting, count))
            return support.report(into: reason, host: bridge.host)
        }
        flow.make = { ctx, configuration, sink, decoder, failure in
            let bridge = contextObject(ctx, as: VideoDecoderFactoryBridge.self)
            do {
                guard let configuration, let sink, let decoder else { throw ModuleError(.failed, "no configuration, sink, or decoder") }
                let flowConfiguration = FlowVideoDecoderConfiguration(reading: configuration)
                guard let format = flowConfiguration.format else { throw ModuleError(.failed, "no format") }
                let made = try bridge.make(
                    VideoDecoderConfiguration(
                        format: VideoFormat(FlowVideoFormat(reading: format)),
                        accepting: pixelFormats(flowConfiguration.accepting, flowConfiguration.accepting_count),
                        heldFrames: Int(flowConfiguration.held_frames),
                        background: flowConfiguration.background != 0
                    ),
                    sink: FrameSink(FlowFrameSink(reading: sink))
                )
                made.write(to: decoder)
                return FLOW_OK
            } catch {
                return bridge.host.fail(failure, error)
            }
        }
        flow.destroy = releaseContext
        return flow
    }
}

private final class TypedVideoDecoderFactoryBridge<Factory: VideoDecoderFactory>: VideoDecoderFactoryBridge {
    let factory: Factory

    init(_ factory: Factory, host: ModuleHost) {
        self.factory = factory
        super.init(host: host)
    }

    override func support(for format: VideoFormat, accepting: Set<VideoPixelFormat>) -> DecoderSupport {
        factory.support(for: format, accepting: accepting)
    }

    override func make(_ configuration: VideoDecoderConfiguration, sink: FrameSink) throws -> FlowVideoDecoder {
        try VideoDecoderBridge.vtable(factory.make(configuration, sink: sink), host: host)
    }
}

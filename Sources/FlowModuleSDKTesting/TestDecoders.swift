import CoreVideo
import FlowModuleABI
public import FlowModuleSDK
import Foundation
import Synchronization

extension DecoderSupport {
    /// From a `support` function's FLOW_SUPPORT_* and reason.
    init(_ code: Int32, reason: String) {
        self = switch code {
        case FLOW_SUPPORT_HARDWARE: .hardware
        case FLOW_SUPPORT_SOFTWARE: .software
        default: .none(reason: reason.isEmpty ? "not supported" : reason)
        }
    }
}

/// Runs a `support` function; the reason it set, freed.
private func support(_ body: (UnsafeMutablePointer<FlowError>) -> Int32) -> DecoderSupport {
    var reason = FlowError.empty()
    let code = body(&reason)
    return DecoderSupport(code, reason: HostState.takeMessage(&reason))
}

// MARK: Video

/// A `FlowVideoDecoderFactory` the module registered.
public final class TestVideoDecoderFactory: Sendable {
    public let id: String
    private let factory: ModuleObject<FlowVideoDecoderFactory>

    init(id: String, vtable: FlowVideoDecoderFactory, lifetime: ModuleLifetime) throws(ModuleError) {
        try require([("support", vtable.support != nil), ("make", vtable.make != nil)], in: "FlowVideoDecoderFactory")
        self.id = id
        factory = ModuleObject(vtable, lifetime: lifetime)
    }

    public func support(for format: VideoFormat, accepting: Set<VideoPixelFormat>) -> DecoderSupport {
        let vtable = factory.vtable
        let arena = ABIArena()
        let types = accepting.map(\.rawValue).sorted()
        return FlowModuleSDKTesting.support { reason in
            types.withUnsafeBufferPointer { types in
                vtable.support?(vtable.ctx, arena.videoFormat(format), types.baseAddress, UInt32(types.count), reason) ?? FLOW_SUPPORT_NONE
            }
        }
    }

    /// As Flow does, refuses a decoder whose output format is not accepted or whose output delay is out of bounds.
    public func make(_ configuration: VideoDecoderConfiguration) throws(ModuleError) -> TestVideoDecoder {
        let vtable = factory.vtable
        let arena = ABIArena()
        let types = configuration.accepting.map(\.rawValue).sorted()
        let sink = FrameRecorder()
        var flow = FlowVideoDecoderConfiguration.empty()
        flow.format = arena.videoFormat(configuration.format)
        flow.accepting = arena.copy(types)
        flow.accepting_count = UInt32(types.count)
        flow.held_frames = Int32(clamping: configuration.heldFrames)
        flow.background = configuration.background ? 1 : 0
        var decoder = FlowVideoDecoder.empty()
        try checked { vtable.make?(vtable.ctx, &flow, sink.vtable, &decoder, $0) ?? FLOW_ERROR_FAILED }
        return try TestVideoDecoder(decoder, accepting: configuration.accepting, sink: sink, factory: factory)
    }
}

/// A `FlowVideoDecoder` the module made; destroyed when released. Records the frames it pushes, checked as Flow
/// checks them.
public final class TestVideoDecoder {
    public let outputFormat: VideoPixelFormat
    public let outputIsNative: Bool
    public let outputDelay: Int
    private let vtable: FlowVideoDecoder
    // Valid until the decoder is destroyed, by the ABI.
    private let sink: FrameRecorder
    private let factory: ModuleObject<FlowVideoDecoderFactory>

    init(_ vtable: FlowVideoDecoder, accepting: Set<VideoPixelFormat>, sink: FrameRecorder,
         factory: ModuleObject<FlowVideoDecoderFactory>) throws(ModuleError) {
        // Checked before any stored property, so a throw runs no deinit.
        let format = VideoPixelFormat(rawValue: vtable.output_format?(vtable.ctx) ?? 0)
        let delay = Int(vtable.output_delay?(vtable.ctx) ?? 0)
        do throws(ModuleError) {
            try require([
                ("output_format", vtable.output_format != nil), ("decode", vtable.decode != nil), ("drain", vtable.drain != nil),
                ("flush", vtable.flush != nil),
            ], in: "FlowVideoDecoder")
            guard accepting.contains(format) else { throw ModuleError(.failed, "output format \(format.rawValue) is not accepted") }
            guard (0...VideoDecoderLimits.maxOutputDelay).contains(delay) else { throw ModuleError(.failed, "output delay \(delay)") }
        } catch {
            vtable.destroy?(vtable.ctx)
            throw error
        }
        outputFormat = format
        outputIsNative = (vtable.output_is_native?(vtable.ctx) ?? 1) != 0
        outputDelay = delay
        self.vtable = vtable
        self.sink = sink
        self.factory = factory
        sink.expect(format)
    }

    deinit {
        vtable.destroy?(vtable.ctx)
    }

    public var framesInFlight: Int { Int(vtable.frames_in_flight?(vtable.ctx) ?? 0) }

    /// Frames pushed so far, in push order.
    public var frames: [VideoFrame] { sink.frames }

    /// Calls of `frames_in_flight_did_decrease`, including one per rejected frame.
    public var framesInFlightDecreases: Int { sink.decreases }

    /// Why each frame Flow would drop was dropped.
    public var rejectedFrames: [String] { sink.rejections }

    public func decode(_ packet: TestPacket) throws(ModuleError) {
        let vtable = vtable
        try packet.withFlowPacket { packet throws(ModuleError) in
            try checked { vtable.decode?(vtable.ctx, packet, $0) ?? FLOW_ERROR_FAILED }
        }
    }

    public func drain() throws(ModuleError) {
        let vtable = vtable
        try checked { vtable.drain?(vtable.ctx, $0) ?? FLOW_ERROR_FAILED }
    }

    public func flush() {
        vtable.flush?(vtable.ctx)
    }
}

/// The FlowFrameSink a decoder pushes to.
final class FrameRecorder: @unchecked Sendable {
    // @unchecked Sendable: the recorded state is guarded by `lock`; frames arrive one at a time on any thread.
    let vtable: UnsafeMutablePointer<FlowFrameSink>
    private let lock = NSLock()
    private var recorded: [VideoFrame] = []
    private var decreaseCount = 0
    private var rejected: [String] = []
    private var expected: VideoPixelFormat?

    init() {
        vtable = .allocate(capacity: 1)
        var flow = FlowFrameSink.empty()
        flow.push = { ctx, frame in
            guard let frame else { return }
            FrameRecorder.from(ctx).push(FlowVideoFrame(reading: frame))
        }
        flow.frames_in_flight_did_decrease = { ctx in
            let recorder = FrameRecorder.from(ctx)
            recorder.lock.withLock { recorder.decreaseCount += 1 }
        }
        vtable.initialize(to: flow)
        vtable.pointee.ctx = Unmanaged.passUnretained(self).toOpaque()
    }

    deinit {
        vtable.deallocate()
    }

    var frames: [VideoFrame] { lock.withLock { recorded } }
    var decreases: Int { lock.withLock { decreaseCount } }
    var rejections: [String] { lock.withLock { rejected } }

    func expect(_ format: VideoPixelFormat) {
        lock.withLock { expected = format }
    }

    private func push(_ frame: FlowVideoFrame) {
        guard let unmanaged = frame.pixel_buffer, let pts = frame.pts.mediaTime else { return reject("a frame without a buffer or time") }
        let buffer = unmanaged.takeUnretainedValue()
        let type = CVPixelBufferGetPixelFormatType(buffer)
        let expected = lock.withLock { self.expected }
        guard CVPixelBufferGetIOSurface(buffer) != nil, expected.map({ type == $0.rawValue || type == $0.fullRangeType }) ?? true else {
            return reject("a frame not IOSurface-backed in the output format")
        }
        let converted = VideoFrame(
            pixelBuffer: buffer,
            pts: pts,
            duration: frame.duration.mediaTime,
            color: ColorInfo(
                primaries: frame.color_primaries, transfer: frame.color_transfer, matrix: frame.color_matrix,
                range: frame.color_range, chromaLocation: frame.chroma_location
            ),
            geometry: FrameGeometry(
                rotation: frame.rotation, mirrored: frame.mirrored,
                pixelAspectNumerator: frame.pixel_aspect_numerator, pixelAspectDenominator: frame.pixel_aspect_denominator
            ),
            generation: frame.generation
        )
        lock.withLock { recorded.append(converted) }
    }

    /// As Flow does: drops the frame, which counts as one fewer in flight.
    private func reject(_ reason: String) {
        lock.withLock {
            rejected.append(reason)
            decreaseCount += 1
        }
    }

    private static func from(_ ctx: UnsafeMutableRawPointer?) -> FrameRecorder {
        // swiftlint:disable:next force_unwrapping - This host sets ctx; the module passes back what it was given.
        Unmanaged<FrameRecorder>.fromOpaque(ctx!).takeUnretainedValue()
    }
}

// MARK: Audio

/// One `FlowPCMSink.write`.
public struct PCMWrite: Sendable, Hashable {
    public var samples: [Float]
    /// `nil`: right after the previous write.
    public var pts: MediaTime?

    public init(samples: [Float], pts: MediaTime?) {
        self.samples = samples
        self.pts = pts
    }
}

/// A `FlowAudioDecoderFactory` the module registered.
public final class TestAudioDecoderFactory: Sendable {
    public let id: String
    private let factory: ModuleObject<FlowAudioDecoderFactory>

    init(id: String, vtable: FlowAudioDecoderFactory, lifetime: ModuleLifetime) throws(ModuleError) {
        try require([("support", vtable.support != nil), ("make", vtable.make != nil)], in: "FlowAudioDecoderFactory")
        self.id = id
        factory = ModuleObject(vtable, lifetime: lifetime)
    }

    public func support(for format: AudioFormat) -> DecoderSupport {
        let vtable = factory.vtable
        let arena = ABIArena()
        return FlowModuleSDKTesting.support { vtable.support?(vtable.ctx, arena.audioFormat(format), $0) ?? FLOW_SUPPORT_NONE }
    }

    public func make(_ format: AudioFormat, output: PCMFormat) throws(ModuleError) -> TestAudioDecoder {
        let vtable = factory.vtable
        let arena = ABIArena()
        let sink = PCMRecorder()
        var configuration = FlowAudioDecoderConfiguration.empty()
        configuration.format = arena.audioFormat(format)
        configuration.output = arena.copy(arena.pcmFormat(output))
        var decoder = FlowAudioDecoder.empty()
        try checked { vtable.make?(vtable.ctx, &configuration, sink.vtable, &decoder, $0) ?? FLOW_ERROR_FAILED }
        return try TestAudioDecoder(decoder, sink: sink, factory: factory)
    }

    /// `nil` if the module does not pack `format` for passthrough.
    public func passthroughFormat(for format: AudioFormat) -> PCMFormat? {
        let vtable = factory.vtable
        guard let passthrough = vtable.passthrough_format else { return nil }
        let arena = ABIArena()
        var output = FlowPCMFormat.empty()
        return passthrough(vtable.ctx, arena.audioFormat(format), &output) != 0 ? PCMFormat(output) : nil
    }
}

/// A `FlowAudioDecoder` the module made; destroyed when released. Records the PCM it writes.
public final class TestAudioDecoder {
    private let vtable: FlowAudioDecoder
    // Valid until the decoder is destroyed, by the ABI.
    private let sink: PCMRecorder
    private let factory: ModuleObject<FlowAudioDecoderFactory>

    init(_ vtable: FlowAudioDecoder, sink: PCMRecorder, factory: ModuleObject<FlowAudioDecoderFactory>) throws(ModuleError) {
        // Checked before any stored property, so a throw runs no deinit.
        do throws(ModuleError) {
            try require([("decode", vtable.decode != nil), ("drain", vtable.drain != nil), ("flush", vtable.flush != nil)], in: "FlowAudioDecoder")
        } catch {
            vtable.destroy?(vtable.ctx)
            throw error
        }
        self.vtable = vtable
        self.sink = sink
        self.factory = factory
    }

    deinit {
        vtable.destroy?(vtable.ctx)
    }

    /// Writes so far, oldest first.
    public var writes: [PCMWrite] { sink.writes.withLock { $0 } }

    public func decode(_ packet: TestPacket) throws(ModuleError) {
        let vtable = vtable
        try packet.withFlowPacket { packet throws(ModuleError) in
            try checked { vtable.decode?(vtable.ctx, packet, $0) ?? FLOW_ERROR_FAILED }
        }
    }

    public func drain() throws(ModuleError) {
        let vtable = vtable
        try checked { vtable.drain?(vtable.ctx, $0) ?? FLOW_ERROR_FAILED }
    }

    public func flush() {
        vtable.flush?(vtable.ctx)
    }
}

/// The FlowPCMSink a decoder writes to.
final class PCMRecorder: Sendable {
    // Written only in init; afterwards only the module reads it.
    nonisolated(unsafe) let vtable: UnsafeMutablePointer<FlowPCMSink>
    let writes = Mutex<[PCMWrite]>([])

    init() {
        vtable = .allocate(capacity: 1)
        var flow = FlowPCMSink.empty()
        flow.write = { ctx, samples, count, pts in
            // swiftlint:disable:next force_unwrapping - This host sets ctx; the module passes back what it was given.
            let recorder = Unmanaged<PCMRecorder>.fromOpaque(ctx!).takeUnretainedValue()
            let write = PCMWrite(samples: Array(UnsafeBufferPointer(start: samples, count: samples == nil ? 0 : Int(count))), pts: pts.mediaTime)
            recorder.writes.withLock { $0.append(write) }
        }
        vtable.initialize(to: flow)
        vtable.pointee.ctx = Unmanaged.passUnretained(self).toOpaque()
    }

    deinit {
        vtable.deallocate()
    }
}

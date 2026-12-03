package import FlowModuleABI
import Synchronization

/// Where an audio decoder writes PCM, from Flow: the PCM ring. Valid until the decoder is released.
public struct PCMSink {
    private let vtable: FlowPCMSink

    package init(_ vtable: FlowPCMSink) {
        self.vtable = vtable
    }

    /// Audio decode thread, only inside `decode` or `drain`.
    /// - Parameters:
    ///   - samples: Interleaved frames in the output `PCMFormat`.
    ///   - pts: Media time of the first frame; `nil` continues right after the previous write.
    public func write(_ samples: UnsafeBufferPointer<Float>, pts: MediaTime?) {
        vtable.write?(vtable.ctx, samples.baseAddress, UInt64(samples.count), FlowTime(pts))
    }
}

/// Makes audio decoders for the formats it supports.
public protocol AudioDecoderFactory: Sendable {
    associatedtype Product: AudioDecoder
    var id: String { get }
    func support(for format: AudioFormat) -> DecoderSupport
    /// Control plane. Decoded audio is resampled to `output` and written to `sink`; with `output.passthrough` set (a
    /// format from `passthroughFormat(for:)`), the packets are written as IEC 61937 bursts in it instead. Throw to fall
    /// back to the next factory.
    func make(_ format: AudioFormat, output: PCMFormat, sink: PCMSink) throws -> Product
    /// Control plane. The format of `format`'s IEC 61937 bursts if `make` packs them for passthrough; `nil` if not.
    func passthroughFormat(for format: AudioFormat) -> PCMFormat?
}

extension AudioDecoderFactory {
    public func passthroughFormat(for format: AudioFormat) -> PCMFormat? { nil }
}

/// Every method runs on the Audio decode thread. Applies the packet's trim and discardable flag to the output.
public protocol AudioDecoder: AnyObject {
    /// Writes the PCM to the sink before returning. Throw only when decoding cannot go on.
    func decode(_ packet: Packet) throws
    /// At end of stream: writes buffered samples (decoder delay, resampler tail).
    func drain() throws
    /// Drops buffered samples and state; keeps resources.
    func flush()
}

// MARK: Bridges

/// An audio decoder as the FlowAudioDecoder Flow calls; `ctx` holds it until `destroy`.
class AudioDecoderBridge {
    let host: ModuleHost

    init(host: ModuleHost) {
        self.host = host
    }

    func decode(_ packet: Packet) throws { preconditionFailure("abstract") }
    func drain() throws { preconditionFailure("abstract") }
    func flush() { preconditionFailure("abstract") }

    static func vtable(_ decoder: some AudioDecoder, host: ModuleHost) -> FlowAudioDecoder {
        var flow = FlowAudioDecoder.empty()
        flow.ctx = Unmanaged.passRetained(TypedAudioDecoderBridge(decoder, host: host) as AudioDecoderBridge).toOpaque()
        flow.decode = { ctx, packet, failure in
            let bridge = contextObject(ctx, as: AudioDecoderBridge.self)
            guard let packet else { return bridge.host.fail(failure, ModuleError(.failed, "no packet")) }
            do {
                try bridge.decode(Packet(FlowPacket(reading: packet), host: bridge.host))
                return FLOW_OK
            } catch {
                return bridge.host.fail(failure, error)
            }
        }
        flow.drain = { ctx, failure in
            let bridge = contextObject(ctx, as: AudioDecoderBridge.self)
            do {
                try bridge.drain()
                return FLOW_OK
            } catch {
                return bridge.host.fail(failure, error)
            }
        }
        flow.flush = { ctx in contextObject(ctx, as: AudioDecoderBridge.self).flush() }
        flow.destroy = releaseContext
        return flow
    }
}

private final class TypedAudioDecoderBridge<Product: AudioDecoder>: AudioDecoderBridge {
    let decoder: Product

    init(_ decoder: Product, host: ModuleHost) {
        self.decoder = decoder
        super.init(host: host)
    }

    override func decode(_ packet: Packet) throws { try decoder.decode(packet) }
    override func drain() throws { try decoder.drain() }
    override func flush() { decoder.flush() }
}

/// An audio decoder factory as the FlowAudioDecoderFactory Flow calls; `ctx` holds it until `destroy`.
class AudioDecoderFactoryBridge {
    let host: ModuleHost
    /// `FlowPCMFormat.passthrough` stays valid until `destroy`: one copy per codec name, from any thread.
    private let passthroughNames = Mutex<[String: FlowStr]>([:])
    private let arena = ABIArena()

    init(host: ModuleHost) {
        self.host = host
    }

    func support(for format: AudioFormat) -> DecoderSupport { preconditionFailure("abstract") }
    func make(_ format: AudioFormat, output: PCMFormat, sink: PCMSink) throws -> FlowAudioDecoder { preconditionFailure("abstract") }
    func passthroughFormat(for format: AudioFormat) -> PCMFormat? { preconditionFailure("abstract") }

    func passthroughName(_ name: String?) -> FlowStr {
        guard let name else { return FlowStr() }
        return passthroughNames.withLock { names in
            if let copy = names[name] { return copy }
            let copy = arena.str(name)
            names[name] = copy
            return copy
        }
    }

    static func vtable(_ factory: some AudioDecoderFactory, host: ModuleHost) -> FlowAudioDecoderFactory {
        var flow = FlowAudioDecoderFactory.empty()
        flow.ctx = Unmanaged.passRetained(TypedAudioDecoderFactoryBridge(factory, host: host) as AudioDecoderFactoryBridge).toOpaque()
        flow.support = { ctx, format, reason in
            let bridge = contextObject(ctx, as: AudioDecoderFactoryBridge.self)
            guard let format else { return DecoderSupport.none(reason: "no format").report(into: reason, host: bridge.host) }
            return bridge.support(for: AudioFormat(FlowAudioFormat(reading: format))).report(into: reason, host: bridge.host)
        }
        flow.make = { ctx, configuration, sink, decoder, failure in
            let bridge = contextObject(ctx, as: AudioDecoderFactoryBridge.self)
            do {
                guard let configuration, let sink, let decoder else { throw ModuleError(.failed, "no configuration, sink, or decoder") }
                let flowConfiguration = FlowAudioDecoderConfiguration(reading: configuration)
                guard let format = flowConfiguration.format, let output = flowConfiguration.output else {
                    throw ModuleError(.failed, "no format or output")
                }
                let made = try bridge.make(
                    AudioFormat(FlowAudioFormat(reading: format)),
                    output: PCMFormat(FlowPCMFormat(reading: output)),
                    sink: PCMSink(FlowPCMSink(reading: sink))
                )
                made.write(to: decoder)
                return FLOW_OK
            } catch {
                return bridge.host.fail(failure, error)
            }
        }
        flow.passthrough_format = { ctx, format, output in
            let bridge = contextObject(ctx, as: AudioDecoderFactoryBridge.self)
            guard let format, let output, let pcm = bridge.passthroughFormat(for: AudioFormat(FlowAudioFormat(reading: format))) else {
                return 0
            }
            var flow = FlowPCMFormat.empty()
            flow.sample_rate = Int32(clamping: pcm.sampleRate)
            flow.channel_count = Int32(clamping: pcm.channelCount)
            flow.passthrough = bridge.passthroughName(pcm.passthrough)
            flow.write(to: output)
            return 1
        }
        flow.destroy = releaseContext
        return flow
    }
}

private final class TypedAudioDecoderFactoryBridge<Factory: AudioDecoderFactory>: AudioDecoderFactoryBridge {
    let factory: Factory

    init(_ factory: Factory, host: ModuleHost) {
        self.factory = factory
        super.init(host: host)
    }

    override func support(for format: AudioFormat) -> DecoderSupport { factory.support(for: format) }
    override func passthroughFormat(for format: AudioFormat) -> PCMFormat? { factory.passthroughFormat(for: format) }

    override func make(_ format: AudioFormat, output: PCMFormat, sink: PCMSink) throws -> FlowAudioDecoder {
        try AudioDecoderBridge.vtable(factory.make(format, output: output, sink: sink), host: host)
    }
}

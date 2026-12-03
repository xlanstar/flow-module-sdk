package import FlowModuleABI

/// Audio sample frames of a packet's decoded output that are not played, at the decoded sample rate.
public struct SampleTrim: Sendable, Hashable {
    /// Dropped from the start (encoder delay).
    public var start: Int32
    /// Dropped from the end (padding).
    public var end: Int32

    public init(start: Int32 = 0, end: Int32 = 0) {
        self.start = start
        self.end = end
    }

    public static let none = SampleTrim()
}

/// A compressed access unit. `bytes` stay valid while `owner` is counted.
public struct Packet: @unchecked Sendable {
    // @unchecked Sendable: `bytes` are immutable and kept alive by `owner`, which Flow counts on any thread.
    public var trackIndex: Int
    public var pts: MediaTime?
    public var dts: MediaTime?
    public var duration: MediaTime?
    public var isKeyframe: Bool
    /// Decode for reference only and drop the output.
    public var isDiscardable: Bool
    public var bytes: UnsafeRawBufferPointer
    /// Keeps `bytes` alive; `nil` only without bytes. From a demuxer, its count passes to Flow. A decoder gets it
    /// borrowed: `retain` it to use `bytes` after `decode` returns, and `release` it later on any thread.
    public var owner: HostReference?
    /// Audio sample frames to drop from the decoded output.
    public var trim: SampleTrim
    /// Zeroed bytes readable after `bytes`.
    public var padding: Int32
    /// Seek generation, set by Flow; decoders copy it to their frames.
    public var generation: UInt32

    public init(
        trackIndex: Int,
        pts: MediaTime?,
        dts: MediaTime? = nil,
        duration: MediaTime? = nil,
        isKeyframe: Bool,
        isDiscardable: Bool = false,
        bytes: UnsafeRawBufferPointer,
        owner: HostReference?,
        trim: SampleTrim = .none,
        padding: Int32 = 0,
        generation: UInt32 = 0
    ) {
        self.trackIndex = trackIndex
        self.pts = pts
        self.dts = dts
        self.duration = duration
        self.isKeyframe = isKeyframe
        self.isDiscardable = isDiscardable
        self.bytes = bytes
        self.owner = owner
        self.trim = trim
        self.padding = padding
        self.generation = generation
    }

    /// A packet the other side passed; `owner` as it is, counted or borrowed per the call.
    @inline(__always)
    package init(_ flow: FlowPacket, host: ModuleHost) {
        self.init(
            trackIndex: Int(flow.track_index),
            pts: flow.pts.mediaTime,
            dts: flow.dts.mediaTime,
            duration: flow.duration.mediaTime,
            isKeyframe: flow.is_keyframe != 0,
            isDiscardable: flow.is_discardable != 0,
            bytes: UnsafeRawBufferPointer(start: flow.bytes, count: flow.bytes == nil ? 0 : Int(clamping: flow.byte_count)),
            owner: flow.owner.map { HostReference(host: host, pointer: $0) },
            trim: SampleTrim(start: max(flow.trim_start, 0), end: max(flow.trim_end, 0)),
            padding: max(flow.padding, 0),
            generation: flow.generation
        )
    }
}

extension FlowPacket {
    @inline(__always)
    package init(_ packet: Packet) {
        self = .empty()
        track_index = Int32(truncatingIfNeeded: packet.trackIndex)
        pts = FlowTime(packet.pts)
        dts = FlowTime(packet.dts)
        duration = FlowTime(packet.duration)
        bytes = packet.bytes.baseAddress?.assumingMemoryBound(to: UInt8.self)
        byte_count = UInt64(packet.bytes.count)
        owner = packet.owner?.pointer
        trim_start = packet.trim.start
        trim_end = packet.trim.end
        padding = packet.padding
        generation = packet.generation
        is_keyframe = packet.isKeyframe ? 1 : 0
        is_discardable = packet.isDiscardable ? 1 : 0
    }
}

/// Makes demuxers for the sources it recognizes.
public protocol DemuxerFactory: Sendable {
    associatedtype Product: Demuxer
    var id: String { get }
    /// Control plane. `.unsupported` if this demuxer cannot read `source`, which is valid only during the call.
    func probe(_ source: HostMediaSource) -> ProbeScore
    /// Control plane. `source` and `opener` stay valid until the demuxer is released.
    func make(_ source: HostMediaSource, opener: MediaOpener) throws -> Product
}

/// A container parser. Every method but `cancel` runs on the Demux thread.
public protocol Demuxer: AnyObject {
    /// Stable after `make`.
    var tracks: [Track] { get }
    /// Embedded files; stable after `make`.
    var attachments: [Attachment] { get }
    /// Before the first `readPacket`, and again when the subtitle track changes; packets of other tracks need not be
    /// read. A track enabled later delivers packets from the next `seek` on.
    func setEnabledTracks(_ indices: Set<Int>)
    /// The next packet in file order; `nil` at the end of the stream. Its `owner` count passes to Flow. Throw only for
    /// errors, which end the playback.
    func readPacket() throws -> Packet?
    /// Repositions so the next packets start at the keyframe at or before `time` for every enabled track; enabled
    /// subtitle tracks also send again the packets still showing there.
    func seek(to time: MediaTime, mode: SeekMode) throws
    /// Any thread, also during `readPacket` or `seek`: makes them return soon and every later call fail. Flow then
    /// cancels the demuxer's source; the demuxer cancels sources it opened itself.
    func cancel()
}

extension Demuxer {
    public var attachments: [Attachment] { [] }
    /// Does nothing: for demuxers that block only in their source.
    public func cancel() {}
}

// MARK: Bridges

/// A demuxer as the FlowDemuxer Flow calls; `ctx` holds it until `destroy`. Tracks and attachments are converted once,
/// as they are stable, and stay with it.
class DemuxerBridge {
    let host: ModuleHost
    let tracks: [FlowTrack]
    let attachments: [FlowAttachment]
    private let arena: ABIArena

    init(tracks: [Track], attachments: [Attachment], host: ModuleHost) {
        let arena = ABIArena()
        self.tracks = tracks.map(arena.track)
        self.attachments = attachments.map(arena.attachment)
        self.arena = arena
        self.host = host
    }

    func setEnabledTracks(_ indices: Set<Int>) { preconditionFailure("abstract") }
    func readPacket() throws -> Packet? { preconditionFailure("abstract") }
    func seek(to time: MediaTime, mode: SeekMode) throws { preconditionFailure("abstract") }
    func cancel() { preconditionFailure("abstract") }

    static func vtable(_ demuxer: some Demuxer, host: ModuleHost) -> FlowDemuxer {
        var flow = FlowDemuxer.empty()
        flow.ctx = Unmanaged.passRetained(TypedDemuxerBridge(demuxer, host: host) as DemuxerBridge).toOpaque()
        flow.track_count = { ctx in UInt32(contextObject(ctx, as: DemuxerBridge.self).tracks.count) }
        flow.track = { ctx, index, track in
            let tracks = contextObject(ctx, as: DemuxerBridge.self).tracks
            guard let track, Int(index) < tracks.count else { return }
            tracks[Int(index)].write(to: track)
        }
        flow.attachment_count = { ctx in UInt32(contextObject(ctx, as: DemuxerBridge.self).attachments.count) }
        flow.attachment = { ctx, index, attachment in
            let attachments = contextObject(ctx, as: DemuxerBridge.self).attachments
            guard let attachment, Int(index) < attachments.count else { return }
            attachments[Int(index)].write(to: attachment)
        }
        flow.set_enabled_tracks = { ctx, indices, count in
            let list = UnsafeBufferPointer(start: indices, count: indices == nil ? 0 : Int(count))
            contextObject(ctx, as: DemuxerBridge.self).setEnabledTracks(Set(list.map { Int($0) }))
        }
        flow.read_packet = { ctx, packet, failure in
            let bridge = contextObject(ctx, as: DemuxerBridge.self)
            do {
                guard let next = try bridge.readPacket() else { return FLOW_END_OF_STREAM }
                if let packet {
                    FlowPacket(next).write(to: packet)
                } else {
                    next.owner?.release()
                }
                return FLOW_OK
            } catch {
                return bridge.host.fail(failure, error)
            }
        }
        flow.seek = { ctx, time, mode, failure in
            let bridge = contextObject(ctx, as: DemuxerBridge.self)
            do {
                try bridge.seek(to: time.mediaTime ?? .zero, mode: mode == FLOW_SEEK_EXACT ? .exact : .keyframe)
                return FLOW_OK
            } catch {
                return bridge.host.fail(failure, error)
            }
        }
        flow.cancel = { ctx in contextObject(ctx, as: DemuxerBridge.self).cancel() }
        flow.destroy = releaseContext
        return flow
    }
}

private final class TypedDemuxerBridge<Product: Demuxer>: DemuxerBridge {
    let demuxer: Product

    init(_ demuxer: Product, host: ModuleHost) {
        self.demuxer = demuxer
        super.init(tracks: demuxer.tracks, attachments: demuxer.attachments, host: host)
    }

    override func setEnabledTracks(_ indices: Set<Int>) { demuxer.setEnabledTracks(indices) }
    override func readPacket() throws -> Packet? { try demuxer.readPacket() }
    override func seek(to time: MediaTime, mode: SeekMode) throws { try demuxer.seek(to: time, mode: mode) }
    override func cancel() { demuxer.cancel() }
}

/// A demuxer factory as the FlowDemuxerFactory Flow calls; `ctx` holds it until `destroy`.
class DemuxerFactoryBridge {
    let host: ModuleHost

    init(host: ModuleHost) {
        self.host = host
    }

    func probe(_ source: HostMediaSource) -> ProbeScore { preconditionFailure("abstract") }
    func make(_ source: HostMediaSource, opener: MediaOpener) throws -> FlowDemuxer { preconditionFailure("abstract") }

    static func vtable(_ factory: some DemuxerFactory, host: ModuleHost) -> FlowDemuxerFactory {
        var flow = FlowDemuxerFactory.empty()
        flow.ctx = Unmanaged.passRetained(TypedDemuxerFactoryBridge(factory, host: host) as DemuxerFactoryBridge).toOpaque()
        flow.probe = { ctx, source in
            let bridge = contextObject(ctx, as: DemuxerFactoryBridge.self)
            guard let source, let wrapped = HostMediaSource(FlowMediaSource(reading: source), host: bridge.host) else {
                return Int32(FLOW_PROBE_UNSUPPORTED)
            }
            return Int32(clamping: bridge.probe(wrapped).rawValue)
        }
        flow.make = { ctx, source, opener, demuxer, failure in
            let bridge = contextObject(ctx, as: DemuxerFactoryBridge.self)
            do {
                guard let source, let opener, let demuxer else { throw ModuleError(.failed, "no source, opener, or demuxer") }
                guard let wrapped = HostMediaSource(FlowMediaSource(reading: source), host: bridge.host) else {
                    throw ModuleError(.failed, "invalid URL \(source.pointee.url?(source.pointee.ctx).string ?? "")")
                }
                try bridge.make(wrapped, opener: MediaOpener(FlowMediaOpener(reading: opener), host: bridge.host)).write(to: demuxer)
                return FLOW_OK
            } catch {
                return bridge.host.fail(failure, error)
            }
        }
        flow.destroy = releaseContext
        return flow
    }
}

private final class TypedDemuxerFactoryBridge<Factory: DemuxerFactory>: DemuxerFactoryBridge {
    let factory: Factory

    init(_ factory: Factory, host: ModuleHost) {
        self.factory = factory
        super.init(host: host)
    }

    override func probe(_ source: HostMediaSource) -> ProbeScore { factory.probe(source) }

    override func make(_ source: HostMediaSource, opener: MediaOpener) throws -> FlowDemuxer {
        try DemuxerBridge.vtable(factory.make(source, opener: opener), host: host)
    }
}

import FlowModuleABI
public import FlowModuleSDK
public import Foundation

/// A vtable the module made. `destroy` runs when the last holder lets go; it holds the module's lifetime meanwhile.
// @unchecked Sendable: `vtable` is immutable, and the ABI lets its functions run on the threads its rules name.
final class ModuleObject<VTable: ModuleVTable>: @unchecked Sendable {
    let vtable: VTable
    private let lifetime: ModuleLifetime

    init(_ vtable: VTable, lifetime: ModuleLifetime) {
        self.vtable = vtable
        self.lifetime = lifetime
    }

    deinit {
        vtable.destroy?(vtable.ctx)
    }
}

/// Runs a module function that takes a `FlowError`; throws its code and the message it set, which this frees.
func checked(_ body: (UnsafeMutablePointer<FlowError>) -> Int32) throws(ModuleError) {
    var error = FlowError.empty()
    let code = body(&error)
    let message = HostState.takeMessage(&error)
    guard code == FLOW_OK else { throw ModuleError(ModuleError.Code(rawValue: code), message) }
}

/// Throws for the first function the module left out.
func require(_ functions: [(name: String, present: Bool)], in type: String) throws(ModuleError) {
    if let missing = functions.first(where: { !$0.present }) { throw ModuleError(.failed, "\(type).\(missing.name) is missing") }
}

// MARK: Media sources

/// A `FlowMediaSourceFactory` the module registered.
public final class TestMediaSourceFactory: Sendable {
    public let id: String
    public let schemes: Set<String>
    private let factory: ModuleObject<FlowMediaSourceFactory>

    init(id: String, schemes: Set<String>, vtable: FlowMediaSourceFactory, host: HostState, lifetime: ModuleLifetime) throws(ModuleError) {
        try require([("open", vtable.open != nil)], in: "FlowMediaSourceFactory")
        self.id = id
        self.schemes = schemes
        factory = ModuleObject(vtable, lifetime: lifetime)
    }

    public func open(_ url: URL) throws(ModuleError) -> TestMediaSource {
        let vtable = factory.vtable
        var source = FlowMediaSource.empty()
        try checked { error in withFlowStr(url.absoluteString) { vtable.open?(vtable.ctx, $0, &source, error) ?? FLOW_ERROR_FAILED } }
        return try TestMediaSource(source, factory: factory)
    }
}

/// A `FlowMediaSource` the module opened; destroyed when released. Pass it to a `TestDemuxerFactory` to demux it.
public final class TestMediaSource: MediaSource, @unchecked Sendable {
    // @unchecked Sendable: `vtable` is immutable; `read` runs on one thread and `cancel` on any, as the ABI says.
    public let url: URL
    private let vtable: FlowMediaSource
    private let factory: ModuleObject<FlowMediaSourceFactory>

    init(_ vtable: FlowMediaSource, factory: ModuleObject<FlowMediaSourceFactory>) throws(ModuleError) {
        // Checked before any stored property, so a throw runs no deinit.
        let text = vtable.url?(vtable.ctx).string ?? ""
        guard vtable.read != nil, let url = URL(string: text) else {
            vtable.destroy?(vtable.ctx)
            throw ModuleError(.failed, vtable.read == nil ? "FlowMediaSource.read is missing" : "invalid URL \(text)")
        }
        self.url = url
        self.vtable = vtable
        self.factory = factory
    }

    deinit {
        vtable.destroy?(vtable.ctx)
    }

    public var isSeekable: Bool { (vtable.is_seekable?(vtable.ctx) ?? 0) != 0 }

    public var length: Int64? {
        let length = vtable.length?(vtable.ctx) ?? -1
        return length >= 0 ? length : nil
    }

    public func read(into buffer: UnsafeMutableRawBufferPointer, at offset: Int64) throws(ModuleError) -> Int {
        var error = FlowError.empty()
        let count = vtable.read?(vtable.ctx, buffer.baseAddress, UInt64(buffer.count), offset, &error) ?? Int64(FLOW_ERROR_FAILED)
        let message = HostState.takeMessage(&error)
        guard count >= 0 else { throw ModuleError(ModuleError.Code(rawValue: Int32(clamping: count)), message) }
        return Int(count)
    }

    public func cancel() {
        vtable.cancel?(vtable.ctx)
    }
}

// MARK: Demuxers

/// A `FlowDemuxerFactory` the module registered.
public final class TestDemuxerFactory: Sendable {
    public let id: String
    private let factory: ModuleObject<FlowDemuxerFactory>
    private let state: HostState

    init(id: String, vtable: FlowDemuxerFactory, host: TestHost, lifetime: ModuleLifetime) throws(ModuleError) {
        try require([("probe", vtable.probe != nil), ("make", vtable.make != nil)], in: "FlowDemuxerFactory")
        self.id = id
        factory = ModuleObject(vtable, lifetime: lifetime)
        state = host.state
    }

    public func probe(_ source: some MediaSource) -> ProbeScore {
        var flow = MediaSourceBridge.vtable(source, host: state.host, destroys: false)
        defer { releaseContext(flow.ctx) }
        return ProbeScore(rawValue: Int(factory.vtable.probe?(factory.vtable.ctx, &flow) ?? FLOW_PROBE_UNSUPPORTED))
    }

    /// - Parameter opener: Opens the URLs the demuxer asks Flow for; by default none.
    public func make(
        _ source: some MediaSource,
        opener: @escaping @Sendable (URL) throws -> any MediaSource = { throw ModuleError(.failed, "no media source for \($0)") }
    ) throws(ModuleError) -> TestDemuxer {
        let vtable = factory.vtable
        let held = HeldSource(MediaSourceBridge.vtable(source, host: state.host, destroys: false))
        let openerBridge = OpenerBridge(opener, host: state.host)
        var demuxer = FlowDemuxer.empty()
        try checked { vtable.make?(vtable.ctx, held.vtable, openerBridge.vtable, &demuxer, $0) ?? FLOW_ERROR_FAILED }
        return try TestDemuxer(demuxer, source: held, opener: openerBridge, factory: factory)
    }
}

/// The source a demuxer reads, at an address that stays until the demuxer is destroyed.
final class HeldSource {
    let vtable: UnsafeMutablePointer<FlowMediaSource>

    init(_ source: FlowMediaSource) {
        vtable = .allocate(capacity: 1)
        vtable.initialize(to: source)
    }

    deinit {
        releaseContext(vtable.pointee.ctx)
        vtable.deallocate()
    }
}

/// FlowMediaOpener over a closure: each source it opens is destroyed by the demuxer.
final class OpenerBridge {
    // swiftlint:disable:next force_unwrapping - `destroy` is a stored field of the C struct.
    static let sizeThroughDestroy = MemoryLayout<FlowMediaSource>.offset(of: \FlowMediaSource.destroy)! + MemoryLayout<Int>.size

    let open: @Sendable (URL) throws -> any MediaSource
    let host: ModuleHost
    let vtable: UnsafeMutablePointer<FlowMediaOpener>

    init(_ open: @escaping @Sendable (URL) throws -> any MediaSource, host: ModuleHost) {
        self.open = open
        self.host = host
        vtable = .allocate(capacity: 1)
        var flow = FlowMediaOpener.empty()
        flow.open = { ctx, url, source, failure in
            // swiftlint:disable:next force_unwrapping - This host sets ctx; the module passes back what it was given.
            let bridge = Unmanaged<OpenerBridge>.fromOpaque(ctx!).takeUnretainedValue()
            do {
                // Without room up to `destroy`, the module could not release the source.
                guard let source, Int(source.pointee.size) >= OpenerBridge.sizeThroughDestroy else {
                    throw ModuleError(.failed, "FlowMediaSource is too small")
                }
                guard let target = URL(string: url.string) else { throw ModuleError(.failed, "invalid URL \(url.string)") }
                try MediaSourceBridge.vtable(bridge.open(target), host: bridge.host, destroys: true).write(to: source)
                return FLOW_OK
            } catch {
                HostState.set(failure, (error as? ModuleError)?.message ?? String(describing: error))
                return FLOW_ERROR_FAILED
            }
        }
        vtable.initialize(to: flow)
        vtable.pointee.ctx = Unmanaged.passUnretained(self).toOpaque()
    }

    deinit {
        vtable.deallocate()
    }
}

/// A `FlowDemuxer` the module made; destroyed when released. Tracks and attachments are read once, as they are stable.
public final class TestDemuxer {
    public let tracks: [Track]
    public let attachments: [Attachment]
    private let vtable: FlowDemuxer
    // Valid until the demuxer is destroyed, by the ABI.
    private let source: HeldSource
    private let opener: OpenerBridge
    private let factory: ModuleObject<FlowDemuxerFactory>

    init(_ vtable: FlowDemuxer, source: HeldSource, opener: OpenerBridge, factory: ModuleObject<FlowDemuxerFactory>) throws(ModuleError) {
        self.vtable = vtable
        self.source = source
        self.opener = opener
        self.factory = factory
        var tracks: [Track] = []
        var attachments: [Attachment] = []
        do throws(ModuleError) {
            try require([
                ("track_count", vtable.track_count != nil), ("track", vtable.track != nil),
                ("set_enabled_tracks", vtable.set_enabled_tracks != nil), ("read_packet", vtable.read_packet != nil),
                ("seek", vtable.seek != nil),
            ], in: "FlowDemuxer")
            for index in 0..<(vtable.track_count?(vtable.ctx) ?? 0) {
                var track = FlowTrack.empty()
                vtable.track?(vtable.ctx, index, &track)
                guard let converted = Track(track) else { throw ModuleError(.failed, "track \(index) lacks the format of its kind") }
                tracks.append(converted)
            }
        } catch {
            self.tracks = []
            self.attachments = []
            throw error
        }
        if let count = vtable.attachment_count, let read = vtable.attachment {
            for index in 0..<count(vtable.ctx) {
                var attachment = FlowAttachment.empty()
                read(vtable.ctx, index, &attachment)
                attachments.append(Attachment(attachment))
            }
        }
        self.tracks = tracks
        self.attachments = attachments
    }

    deinit {
        vtable.destroy?(vtable.ctx)
    }

    public func setEnabledTracks(_ indices: Set<Int>) {
        let list = indices.sorted().map { Int32(truncatingIfNeeded: $0) }
        list.withUnsafeBufferPointer { vtable.set_enabled_tracks?(vtable.ctx, $0.baseAddress, UInt32($0.count)) }
    }

    /// The next packet; `nil` at the end of the stream.
    public func readPacket() throws(ModuleError) -> TestPacket? {
        var packet = FlowPacket.empty()
        var error = FlowError.empty()
        let code = vtable.read_packet?(vtable.ctx, &packet, &error) ?? FLOW_ERROR_FAILED
        let message = HostState.takeMessage(&error)
        switch code {
        case FLOW_OK: return try TestPacket(taking: packet)
        case FLOW_END_OF_STREAM: return nil
        default: throw ModuleError(ModuleError.Code(rawValue: code), message)
        }
    }

    public func seek(to time: MediaTime, mode: SeekMode) throws(ModuleError) {
        let vtable = vtable
        let flowMode = mode == .exact ? FLOW_SEEK_EXACT : FLOW_SEEK_KEYFRAME
        try checked { vtable.seek?(vtable.ctx, FlowTime(value: time.value, timescale: time.timescale), flowMode, $0) ?? FLOW_ERROR_FAILED }
    }

    public func cancel() {
        vtable.cancel?(vtable.ctx)
    }
}

/// A packet for a decoder: from a `TestDemuxer`, holding the count the module passed, or made from bytes, as Flow's own
/// demuxers make them.
public final class TestPacket: @unchecked Sendable {
    // @unchecked Sendable: immutable; the owner is counted on any thread.
    let flow: FlowPacket

    /// A packet of `bytes`, followed by 64 zeroed bytes of padding, owned by Flow.
    public init(
        bytes: [UInt8],
        trackIndex: Int = 0,
        pts: MediaTime? = nil,
        dts: MediaTime? = nil,
        duration: MediaTime? = nil,
        isKeyframe: Bool = true,
        isDiscardable: Bool = false,
        trim: SampleTrim = .none,
        generation: UInt32 = 0
    ) {
        let owner = PacketBytes(bytes, padding: 64)
        var flow = FlowPacket(Packet(
            trackIndex: trackIndex, pts: pts, dts: dts, duration: duration, isKeyframe: isKeyframe, isDiscardable: isDiscardable,
            bytes: UnsafeRawBufferPointer(rebasing: owner.bytes[0..<bytes.count]), owner: nil, trim: trim, padding: 64,
            generation: generation
        ))
        flow.owner = OpaquePointer(Unmanaged.passRetained(owner).toOpaque())
        self.flow = flow
    }

    init(taking flow: FlowPacket) throws(ModuleError) {
        guard flow.owner != nil || flow.byte_count == 0 else { throw ModuleError(.failed, "a packet with bytes but no owner") }
        self.flow = flow
    }

    deinit {
        if let owner = flow.owner { Unmanaged<AnyObject>.fromOpaque(UnsafeRawPointer(owner)).release() }
    }

    public var trackIndex: Int { Int(flow.track_index) }
    public var pts: MediaTime? { flow.pts.mediaTime }
    public var dts: MediaTime? { flow.dts.mediaTime }
    public var duration: MediaTime? { flow.duration.mediaTime }
    public var isKeyframe: Bool { flow.is_keyframe != 0 }
    public var isDiscardable: Bool { flow.is_discardable != 0 }
    public var trim: SampleTrim { SampleTrim(start: flow.trim_start, end: flow.trim_end) }
    public var padding: Int32 { flow.padding }
    public var generation: UInt32 { flow.generation }

    /// A copy of the bytes.
    public var bytes: [UInt8] {
        guard let bytes = flow.bytes else { return [] }
        return Array(UnsafeBufferPointer(start: bytes, count: Int(clamping: flow.byte_count)))
    }

    /// Calls the module with the packet, its owner borrowed.
    func withFlowPacket<Result>(_ body: (UnsafePointer<FlowPacket>) throws(ModuleError) -> Result) throws(ModuleError) -> Result {
        var flow = flow
        defer { withExtendedLifetime(self) {} }
        return try body(&flow)
    }
}

/// Bytes a packet made by Flow points into.
final class PacketBytes: Sendable {
    // Immutable after init; freed in deinit.
    nonisolated(unsafe) let bytes: UnsafeMutableRawBufferPointer

    init(_ values: [UInt8], padding: Int) {
        bytes = .allocate(byteCount: values.count + padding, alignment: 16)
        bytes.initializeMemory(as: UInt8.self, repeating: 0)
        bytes.copyBytes(from: values)
    }

    deinit {
        bytes.deallocate()
    }
}

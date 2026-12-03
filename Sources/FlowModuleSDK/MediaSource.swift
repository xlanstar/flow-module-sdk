package import FlowModuleABI
public import Foundation

/// Random-access bytes.
public protocol MediaSource: Sendable {
    /// Stable.
    var url: URL { get }
    var isSeekable: Bool { get }
    /// Total size; `nil` if unknown (live).
    var length: Int64? { get }
    /// Demux thread, may block on I/O: reads up to `buffer.count` bytes at `offset`; returns the count, 0 at end of file.
    func read(into buffer: UnsafeMutableRawBufferPointer, at offset: Int64) throws -> Int
    /// Any thread: makes a blocked `read` return soon and every later one throw. Cannot be undone.
    func cancel()
}

extension MediaSource {
    /// Does nothing: for sources whose reads never block for long.
    public func cancel() {}
}

/// Opens media sources for URL schemes it handles.
public protocol MediaSourceFactory: Sendable {
    associatedtype Product: MediaSource
    /// Stable id, e.g. `com.example.smb.source`.
    var id: String { get }
    /// Lowercased URL schemes, e.g. `["smb"]`.
    var schemes: Set<String> { get }
    /// Control plane, may block on I/O. Throw to let the next factory try.
    func open(_ url: URL) throws -> Product
}

/// A media source from Flow: the one a demuxer reads, or one `MediaOpener` opened.
public final class HostMediaSource: MediaSource, @unchecked Sendable {
    // @unchecked Sendable: `vtable` is immutable, and Flow's source follows the threads MediaSource names.
    public let url: URL
    private let vtable: FlowMediaSource
    private let host: ModuleHost

    /// `nil` for a source whose URL does not parse.
    package init?(_ vtable: FlowMediaSource, host: ModuleHost) {
        guard let text = vtable.url?(vtable.ctx).string, let url = URL(string: text) else {
            vtable.destroy?(vtable.ctx)
            return nil
        }
        self.url = url
        self.vtable = vtable
        self.host = host
    }

    deinit {
        // Only sources from MediaOpener have one: the demuxer's stays Flow's.
        vtable.destroy?(vtable.ctx)
    }

    public var isSeekable: Bool {
        (vtable.is_seekable?(vtable.ctx) ?? 0) != 0
    }

    public var length: Int64? {
        let length = vtable.length?(vtable.ctx) ?? -1
        return length >= 0 ? length : nil
    }

    public func read(into buffer: UnsafeMutableRawBufferPointer, at offset: Int64) throws(ModuleError) -> Int {
        guard let read = vtable.read else { throw ModuleError(.failed, "the source cannot be read") }
        var error = FlowError.empty()
        let count = read(vtable.ctx, buffer.baseAddress, UInt64(buffer.count), offset, &error)
        let message = host.takeMessage(&error)
        guard count >= 0 else { throw ModuleError(ModuleError.Code(rawValue: Int32(clamping: count)), message) }
        return Int(count)
    }

    public func cancel() {
        vtable.cancel?(vtable.ctx)
    }
}

/// Opens further URLs through the media sources registered in Flow, for demuxers of playlists and segments.
public struct MediaOpener: @unchecked Sendable {
    // @unchecked Sendable: Flow's opener may be called on any thread while the demuxer lives.
    private let vtable: FlowMediaOpener
    private let host: ModuleHost

    package init(_ vtable: FlowMediaOpener, host: ModuleHost) {
        self.vtable = vtable
        self.host = host
    }

    /// Control plane, may block on I/O.
    public func open(_ url: URL) throws(ModuleError) -> HostMediaSource {
        guard let open = vtable.open else { throw ModuleError(.failed, "Flow opens no URLs") }
        var source = FlowMediaSource.empty()
        try host.check { error in withFlowStr(url.absoluteString) { open(vtable.ctx, $0, &source, error) } }
        guard let opened = HostMediaSource(source, host: host) else { throw ModuleError(.failed, "Flow opened an invalid URL") }
        return opened
    }
}

// MARK: Bridges

/// A media source as the FlowMediaSource Flow reads; `ctx` holds it. Subclassed per source type, so the data plane calls
/// the source without an existential.
package class MediaSourceBridge {
    let host: ModuleHost
    let url: FlowStr
    private let arena = ABIArena()

    init(url: URL, host: ModuleHost) {
        self.host = host
        self.url = arena.str(url.absoluteString)
    }

    func isSeekable() -> Bool { preconditionFailure("abstract") }
    func length() -> Int64 { preconditionFailure("abstract") }
    func read(into buffer: UnsafeMutableRawBufferPointer, at offset: Int64) throws -> Int { preconditionFailure("abstract") }
    func cancel() { preconditionFailure("abstract") }

    /// The vtable of `source`, whose `ctx` holds a count on its bridge. With `destroys`, `destroy` releases it; without,
    /// as for the source Flow passes a demuxer, the caller releases `ctx` once the demuxer is destroyed.
    package static func vtable(_ source: some MediaSource, host: ModuleHost, destroys: Bool) -> FlowMediaSource {
        var flow = FlowMediaSource.empty()
        flow.ctx = Unmanaged.passRetained(TypedMediaSourceBridge(source, host: host) as MediaSourceBridge).toOpaque()
        flow.url = { ctx in contextObject(ctx, as: MediaSourceBridge.self).url }
        flow.is_seekable = { ctx in contextObject(ctx, as: MediaSourceBridge.self).isSeekable() ? 1 : 0 }
        flow.length = { ctx in contextObject(ctx, as: MediaSourceBridge.self).length() }
        flow.read = { ctx, buffer, count, offset, failure in
            let bridge = contextObject(ctx, as: MediaSourceBridge.self)
            do {
                let buffer = UnsafeMutableRawBufferPointer(start: buffer, count: buffer == nil ? 0 : Int(clamping: count))
                return try Int64(bridge.read(into: buffer, at: offset))
            } catch {
                return Int64(bridge.host.fail(failure, error))
            }
        }
        flow.cancel = { ctx in contextObject(ctx, as: MediaSourceBridge.self).cancel() }
        flow.destroy = destroys ? releaseContext : nil
        return flow
    }
}

private final class TypedMediaSourceBridge<Source: MediaSource>: MediaSourceBridge {
    let source: Source

    init(_ source: Source, host: ModuleHost) {
        self.source = source
        super.init(url: source.url, host: host)
    }

    override func isSeekable() -> Bool { source.isSeekable }
    override func length() -> Int64 { source.length ?? -1 }
    override func read(into buffer: UnsafeMutableRawBufferPointer, at offset: Int64) throws -> Int { try source.read(into: buffer, at: offset) }
    override func cancel() { source.cancel() }
}

/// A media source factory as the FlowMediaSourceFactory Flow calls; `ctx` holds it until `destroy`.
class MediaSourceFactoryBridge {
    // swiftlint:disable:next force_unwrapping - `destroy` is a stored field of the C struct.
    static let sizeThroughDestroy = MemoryLayout<FlowMediaSource>.offset(of: \FlowMediaSource.destroy)! + MemoryLayout<Int>.size

    let host: ModuleHost

    init(host: ModuleHost) {
        self.host = host
    }

    func open(_ url: URL) throws -> FlowMediaSource { preconditionFailure("abstract") }

    static func vtable(_ factory: some MediaSourceFactory, host: ModuleHost) -> FlowMediaSourceFactory {
        var flow = FlowMediaSourceFactory.empty()
        flow.ctx = Unmanaged.passRetained(TypedMediaSourceFactoryBridge(factory, host: host) as MediaSourceFactoryBridge).toOpaque()
        flow.open = { ctx, url, source, failure in
            let bridge = contextObject(ctx, as: MediaSourceFactoryBridge.self)
            do {
                // Without room up to `destroy`, Flow could not release the source.
                guard let source, Int(source.pointee.size) >= MediaSourceFactoryBridge.sizeThroughDestroy else {
                    throw ModuleError(.failed, "FlowMediaSource is too small")
                }
                guard let target = URL(string: url.string) else { throw ModuleError(.failed, "invalid URL \(url.string)") }
                try bridge.open(target).write(to: source)
                return FLOW_OK
            } catch {
                return bridge.host.fail(failure, error)
            }
        }
        flow.destroy = releaseContext
        return flow
    }
}

private final class TypedMediaSourceFactoryBridge<Factory: MediaSourceFactory>: MediaSourceFactoryBridge {
    let factory: Factory

    init(_ factory: Factory, host: ModuleHost) {
        self.factory = factory
        super.init(host: host)
    }

    override func open(_ url: URL) throws -> FlowMediaSource {
        try MediaSourceBridge.vtable(factory.open(url), host: host, destroys: true)
    }
}

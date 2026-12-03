package import FlowModuleABI

/// Registers the module's components with Flow (`FlowComponentRegistry`): one `register(_:)` overload per kind. Main
/// thread, from `activate` until `deactivate`; afterwards it throws `.revoked`. A component of a capability Flow or the
/// module's `uses` lacks throws `.incompatible`.
@MainActor
public struct ComponentRegistry {
    private let vtable: FlowComponentRegistry
    private let host: ModuleHost

    package init(_ vtable: FlowComponentRegistry, host: ModuleHost) {
        self.vtable = vtable
        self.host = host
    }

    public func register(_ factory: some MediaSourceFactory) throws(ModuleError) {
        try register(
            vtable.register_media_source, MediaSourceFactoryBridge.vtable(factory, host: host),
            id: factory.id, schemes: factory.schemes.sorted()
        )
    }

    public func register(_ factory: some DemuxerFactory) throws(ModuleError) {
        try register(vtable.register_demuxer, DemuxerFactoryBridge.vtable(factory, host: host), id: factory.id)
    }

    public func register(_ factory: some VideoDecoderFactory) throws(ModuleError) {
        try register(vtable.register_video_decoder, VideoDecoderFactoryBridge.vtable(factory, host: host), id: factory.id)
    }

    public func register(_ factory: some AudioDecoderFactory) throws(ModuleError) {
        try register(vtable.register_audio_decoder, AudioDecoderFactoryBridge.vtable(factory, host: host), id: factory.id)
    }

    public func register(_ factory: some SubtitleDecoderFactory) throws(ModuleError) {
        try register(vtable.register_subtitle_decoder, SubtitleDecoderFactoryBridge.vtable(factory, host: host), id: factory.id)
    }

    /// Passes `factory` to Flow, which copies it and destroys it once unused; on an error the module keeps it, so its
    /// bridge goes here.
    private func register<Factory: ModuleVTable>(
        _ function: ((UnsafeMutableRawPointer?, UnsafePointer<FlowComponentInfo>?, UnsafePointer<Factory>?, UnsafeMutablePointer<FlowError>?) -> Int32)?,
        _ factory: Factory,
        id: String,
        schemes: [String] = []
    ) throws(ModuleError) {
        guard let function else {
            factory.destroy?(factory.ctx)
            throw ModuleError(.incompatible, "Flow cannot register this kind of component")
        }
        let arena = ABIArena()
        let names = schemes.map(arena.str)
        var info = FlowComponentInfo.empty()
        info.id = arena.str(id)
        info.schemes = arena.copy(names)
        info.scheme_count = UInt32(names.count)
        var factory = factory
        do {
            try host.check { function(vtable.ctx, &info, &factory, $0) }
        } catch {
            factory.destroy?(factory.ctx)
            throw error
        }
    }
}

/// A vtable this side made: `ctx`, functions, and `destroy`.
package protocol ModuleVTable: ABIStruct {
    var ctx: UnsafeMutableRawPointer! { get }
    var destroy: (@convention(c) (UnsafeMutableRawPointer?) -> Void)! { get }
}

extension FlowMediaSourceFactory: ModuleVTable {}
extension FlowDemuxerFactory: ModuleVTable {}
extension FlowVideoDecoderFactory: ModuleVTable {}
extension FlowAudioDecoderFactory: ModuleVTable {}
extension FlowSubtitleDecoderFactory: ModuleVTable {}
extension FlowMediaSource: ModuleVTable {}
extension FlowDemuxer: ModuleVTable {}
extension FlowVideoDecoder: ModuleVTable {}
extension FlowAudioDecoder: ModuleVTable {}
extension FlowSubtitleDecoder: ModuleVTable {}

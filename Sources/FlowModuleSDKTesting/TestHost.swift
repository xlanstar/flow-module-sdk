import Darwin
import FlowModuleABI
public import FlowModuleSDK
public import Foundation
import Synchronization

/// A module's entry point, `flow_module_v0`, as a Swift function:
///
/// ```swift
/// let host = try TestHost(entry: { host, module, error in
///     FlowModuleSDK.entry(MyModule.self, host: host, module: module, error: error)
/// })
/// ```
public typealias ModuleEntryPoint = @convention(c) (UnsafeRawPointer?, UnsafeMutableRawPointer?, UnsafeMutableRawPointer?) -> Int32

/// A fake Flow for one module: calls its entry point, activates it, and drives the components it registers through
/// flow_module.h as Flow does, so a module can be tested without Flow. Registration follows Flow's rules: main thread,
/// only while active, only capabilities both sides list.
@MainActor
public final class TestHost {
    /// What `FlowHost.log` received.
    public struct LogEntry: Sendable, Hashable {
        public var level: LogLevel
        public var message: String

        public init(_ level: LogLevel, _ message: String) {
            self.level = level
            self.message = message
        }
    }

    /// The capabilities the module lists in `FlowModule.uses`.
    public let uses: Set<Capability>
    public private(set) var isActive = false
    /// Components of the current activation, in registration order.
    public private(set) var mediaSources: [TestMediaSourceFactory] = []
    public private(set) var demuxers: [TestDemuxerFactory] = []
    public private(set) var videoDecoders: [TestVideoDecoderFactory] = []
    public private(set) var audioDecoders: [TestAudioDecoderFactory] = []
    public private(set) var subtitleDecoders: [TestSubtitleDecoderFactory] = []

    let state: HostState
    private let module: FlowModuleABI.FlowModule
    private let registry: RegistryState

    /// Calls `entry` with a host listing `capabilities`; `storage` is what `FlowHost.storage_directory` makes and returns
    /// from the first activation on (none if `nil`).
    public init(entry: ModuleEntryPoint, capabilities: Set<Capability> = Capability.all, storage: URL? = nil) throws(ModuleError) {
        let state = HostState(capabilities: capabilities, storage: storage)
        var module = FlowModuleABI.FlowModule.empty()
        var error = FlowError.empty()
        let code = withUnsafeMutablePointer(to: &module) { module in
            withUnsafeMutablePointer(to: &error) { entry(state.vtable, module, $0) }
        }
        let message = HostState.takeMessage(&error)
        guard code == FLOW_OK else { throw ModuleError(ModuleError.Code(rawValue: code), message) }
        guard module.activate != nil else { throw ModuleError(.failed, "FlowModule.activate is missing") }
        var uses: Set<Capability> = []
        if let list = module.uses {
            for index in 0..<Int(module.use_count) {
                uses.insert(Capability(rawValue: list[index].string))
            }
        }
        self.uses = uses
        self.module = module
        self.state = state
        state.lifetime.takeUnretainedValue().module = module
        registry = RegistryState(capabilities: Set(capabilities.intersection(uses).map(\.rawValue)))
        registry.host = self
    }

    /// What the module logged, oldest first.
    public var logs: [LogEntry] { state.logs.withLock { $0 } }

    /// References from `FlowHost.ref_make` not released yet.
    public var liveReferences: Int { state.references.load(ordering: .relaxed) }

    /// `FlowModule.destroy` ran: after `retire()`, once every component, object, and reference made from the module was
    /// released.
    public var isDestroyed: Bool { state.destroyed.value.load(ordering: .relaxed) }

    /// `FlowModule.activate`: the module registers its components.
    public func activate() throws(ModuleError) {
        guard !state.isRetired.load(ordering: .relaxed) else { throw ModuleError(.failed, "the module is retired") }
        guard !isActive else { return }
        isActive = true
        var error = FlowError.empty()
        let code = module.activate?(module.ctx, registry.vtable, &error) ?? FLOW_ERROR_FAILED
        let message = HostState.takeMessage(&error)
        guard code == FLOW_OK else {
            revoke()
            throw ModuleError(ModuleError.Code(rawValue: code), message)
        }
    }

    /// `FlowModule.deactivate`; registrations are revoked and the components released.
    public func deactivate() {
        guard isActive else { return }
        module.deactivate?(module.ctx)
        revoke()
    }

    /// As when the module is uninstalled: deactivates it, and lets `FlowModule.destroy` run once everything made from it
    /// is released.
    public func retire() {
        deactivate()
        guard !state.isRetired.exchange(true, ordering: .relaxed) else { return }
        state.lifetime.release()
    }

    private func revoke() {
        isActive = false
        mediaSources = []
        demuxers = []
        videoDecoders = []
        audioDecoders = []
        subtitleDecoders = []
    }

    /// Registers a component the module passed, as Flow's registry does.
    fileprivate func register(_ capability: Capability, _ id: String, _ add: (ModuleLifetime) throws(ModuleError) -> Void) throws(ModuleError) {
        guard isActive else { throw ModuleError(.revoked, "the module is deactivated") }
        guard registry.capabilities.contains(capability.rawValue) else {
            throw ModuleError(.incompatible, "\(capability.rawValue) is not used by both Flow and the module")
        }
        guard !id.isEmpty else { throw ModuleError(.failed, "a component without an id") }
        try add(state.lifetime.takeUnretainedValue())
    }

    fileprivate func add(_ factory: TestMediaSourceFactory) { mediaSources.append(factory) }
    fileprivate func add(_ factory: TestDemuxerFactory) { demuxers.append(factory) }
    fileprivate func add(_ factory: TestVideoDecoderFactory) { videoDecoders.append(factory) }
    fileprivate func add(_ factory: TestAudioDecoderFactory) { audioDecoders.append(factory) }
    fileprivate func add(_ factory: TestSubtitleDecoderFactory) { subtitleDecoders.append(factory) }
}

/// What `FlowHost.ctx` points to. Never freed, like Flow's: the module may call its host at any time.
final class HostState: Sendable {
    // Written only in init; afterwards only the module reads it.
    nonisolated(unsafe) let vtable: UnsafeMutablePointer<FlowHost>
    /// For the SDK's bridges of what this host passes the module, such as a demuxer's source.
    let host: ModuleHost
    let logs = Mutex<[TestHost.LogEntry]>([])
    let references = Atomic<Int>(0)
    let destroyed = Flag()
    let isRetired = Atomic<Bool>(false)
    /// Each reference and component holds it; the host's own count goes at `retire()`.
    let lifetime: Unmanaged<ModuleLifetime>
    private let storage: URL?
    private let storagePath = Mutex<UInt>(0)
    private let arena = ABIArena()

    init(capabilities: Set<Capability>, storage: URL?) {
        self.storage = storage
        let destroyed = destroyed
        lifetime = Unmanaged.passRetained(ModuleLifetime { destroyed.value.store(true, ordering: .relaxed) })
        let names = capabilities.map(\.rawValue).sorted().map(arena.str)
        vtable = .allocate(capacity: 1)
        var flow = FlowHost.empty()
        flow.capabilities = arena.copy(names)
        flow.capability_count = UInt32(names.count)
        flow.log = { ctx, level, message in
            let entry = TestHost.LogEntry(LogLevel(rawValue: level), message.string)
            HostState.from(ctx).logs.withLock { $0.append(entry) }
        }
        flow.error_set = { _, error, message in HostState.set(error, message.string) }
        flow.error_clear = { _, error in
            guard let error else { return }
            _ = HostState.takeMessage(&error.pointee)
        }
        flow.ref_make = { ctx, object, release in
            let state = HostState.from(ctx)
            let reference = ModuleReference(object: object, release: release, state: state)
            return OpaquePointer(Unmanaged.passRetained(reference).toOpaque())
        }
        flow.ref_retain = { _, reference in
            guard let reference else { return }
            _ = Unmanaged<AnyObject>.fromOpaque(UnsafeRawPointer(reference)).retain()
        }
        flow.ref_release = { _, reference in
            guard let reference else { return }
            Unmanaged<AnyObject>.fromOpaque(UnsafeRawPointer(reference)).release()
        }
        flow.storage_directory = { ctx, path, error in
            HostState.from(ctx).storageDirectory(path, error)
        }
        vtable.initialize(to: flow)
        host = ModuleHost(borrowing: vtable)
        vtable.pointee.ctx = Unmanaged.passRetained(self).toOpaque()
    }

    static func from(_ ctx: UnsafeMutableRawPointer?) -> HostState {
        // swiftlint:disable:next force_unwrapping - This host sets ctx; the module passes back what it was given.
        Unmanaged<HostState>.fromOpaque(ctx!).takeUnretainedValue()
    }

    private func storageDirectory(_ path: UnsafeMutablePointer<FlowStr>?, _ failure: UnsafeMutablePointer<FlowError>?) -> Int32 {
        guard let path, let storage else {
            HostState.set(failure, "no storage")
            return FLOW_ERROR_FAILED
        }
        do {
            try FileManager.default.createDirectory(at: storage, withIntermediateDirectories: true)
        } catch {
            HostState.set(failure, String(describing: error))
            return FLOW_ERROR_FAILED
        }
        let copy = storagePath.withLock { address in
            if address == 0 {
                let text = arena.str(storage.path(percentEncoded: false))
                address = UInt(bitPattern: arena.copy(text))
            }
            return address
        }
        // swiftlint:disable:next force_unwrapping - Set above, never freed.
        path.pointee = UnsafePointer<FlowStr>(bitPattern: copy)!.pointee
        return FLOW_OK
    }

    // MARK: Errors

    /// FlowHost.error_set: copies `message` with malloc, freeing the one set before.
    static func set(_ error: UnsafeMutablePointer<FlowError>?, _ message: String) {
        guard let error, Int(error.pointee.size) >= MemoryLayout<FlowError>.size else { return }
        free(UnsafeMutableRawPointer(mutating: error.pointee.message.data))
        let bytes = Array(message.utf8)
        guard let copy = malloc(max(bytes.count, 1))?.assumingMemoryBound(to: CChar.self) else {
            error.pointee.message = FlowStr()
            return
        }
        for (index, byte) in bytes.enumerated() {
            copy[index] = CChar(bitPattern: byte)
        }
        error.pointee.message = FlowStr(data: copy, length: UInt64(bytes.count))
    }

    /// The message `set` wrote, freed and cleared.
    static func takeMessage(_ error: inout FlowError) -> String {
        let message = error.message.string
        free(UnsafeMutableRawPointer(mutating: error.message.data))
        error.message = FlowStr()
        return message
    }
}

final class Flag: Sendable {
    let value = Atomic<Bool>(false)
}

/// A FlowRef from `ref_make`: releases the module's object when the last count goes.
// @unchecked Sendable: immutable, and the ABI lets `release` run on any thread.
final class ModuleReference: @unchecked Sendable {
    private let object: UnsafeMutableRawPointer?
    private let release: (@convention(c) (UnsafeMutableRawPointer?) -> Void)?
    private let state: HostState
    /// Holds `FlowModule.destroy` off until after `release`.
    private let lifetime: ModuleLifetime

    init(object: UnsafeMutableRawPointer?, release: (@convention(c) (UnsafeMutableRawPointer?) -> Void)?, state: HostState) {
        self.object = object
        self.release = release
        self.state = state
        lifetime = state.lifetime.takeUnretainedValue()
        state.references.wrappingAdd(1, ordering: .relaxed)
    }

    deinit {
        release?(object)
        state.references.wrappingSubtract(1, ordering: .relaxed)
    }
}

/// Calls `FlowModule.destroy` once the module is retired and every component, object, and reference made from it is
/// gone, as each holds this.
// @unchecked Sendable: `module` is written once, on the main thread, before anything else holds this.
final class ModuleLifetime: @unchecked Sendable {
    var module: FlowModuleABI.FlowModule?
    private let destroyed: @Sendable () -> Void

    init(destroyed: @escaping @Sendable () -> Void) {
        self.destroyed = destroyed
    }

    deinit {
        guard let module else { return }
        module.destroy?(module.ctx)
        destroyed()
    }
}

/// The FlowComponentRegistry the module registers through. Never freed: the module may keep it.
@MainActor
final class RegistryState {
    let capabilities: Set<String>
    weak var host: TestHost?
    let vtable: UnsafeMutablePointer<FlowComponentRegistry>

    init(capabilities: Set<String>) {
        self.capabilities = capabilities
        vtable = .allocate(capacity: 1)
        var flow = FlowComponentRegistry.empty()
        flow.register_media_source = { ctx, info, factory, error in
            RegistryState.register(ctx, .mediaSource, info, factory, error) { host, id, schemes, factory, lifetime throws(ModuleError) in
                try host.add(TestMediaSourceFactory(id: id, schemes: schemes, vtable: factory, host: host.state, lifetime: lifetime))
            }
        }
        flow.register_demuxer = { ctx, info, factory, error in
            RegistryState.register(ctx, .mediaDemuxer, info, factory, error) { host, id, _, factory, lifetime throws(ModuleError) in
                try host.add(TestDemuxerFactory(id: id, vtable: factory, host: host, lifetime: lifetime))
            }
        }
        flow.register_video_decoder = { ctx, info, factory, error in
            RegistryState.register(ctx, .videoDecoder, info, factory, error) { host, id, _, factory, lifetime throws(ModuleError) in
                try host.add(TestVideoDecoderFactory(id: id, vtable: factory, lifetime: lifetime))
            }
        }
        flow.register_audio_decoder = { ctx, info, factory, error in
            RegistryState.register(ctx, .audioDecoder, info, factory, error) { host, id, _, factory, lifetime throws(ModuleError) in
                try host.add(TestAudioDecoderFactory(id: id, vtable: factory, lifetime: lifetime))
            }
        }
        flow.register_subtitle_decoder = { ctx, info, factory, error in
            RegistryState.register(ctx, .subtitlesDecoder, info, factory, error) { host, id, _, factory, lifetime throws(ModuleError) in
                try host.add(TestSubtitleDecoderFactory(id: id, vtable: factory, lifetime: lifetime))
            }
        }
        vtable.initialize(to: flow)
        vtable.pointee.ctx = Unmanaged.passRetained(self).toOpaque()
    }

    /// One `register_*`: on the main thread, copies `info` and `factory` and lets `add` wrap it; reports a failure in
    /// `error`, in which case the module keeps the factory.
    // swiftlint:disable:next function_parameter_count - The C function's four, then what each kind differs in.
    private nonisolated static func register<VTable: ABIStruct>(
        _ ctx: UnsafeMutableRawPointer?,
        _ capability: Capability,
        _ info: UnsafePointer<FlowComponentInfo>?,
        _ factory: UnsafePointer<VTable>?,
        _ failure: UnsafeMutablePointer<FlowError>?,
        _ add: @MainActor (TestHost, String, Set<String>, VTable, ModuleLifetime) throws(ModuleError) -> Void
    ) -> Int32 {
        guard pthread_main_np() != 0 else {
            HostState.set(failure, "registry called off the main thread")
            return FLOW_ERROR_FAILED
        }
        guard let ctx, let info, let factory else {
            HostState.set(failure, "no info or factory")
            return FLOW_ERROR_FAILED
        }
        let componentInfo = FlowComponentInfo(reading: info)
        // The module's, used on the main thread it registered on.
        nonisolated(unsafe) let vtable = VTable(reading: factory)
        nonisolated(unsafe) let failure = failure
        let id = componentInfo.id.string
        var schemes: Set<String> = []
        if let list = componentInfo.schemes {
            for index in 0..<Int(componentInfo.scheme_count) {
                schemes.insert(list[index].string.lowercased())
            }
        }
        let address = UInt(bitPattern: ctx)
        return MainActor.assumeIsolated {
            // swiftlint:disable:next force_unwrapping - The address of this registry.
            let state = Unmanaged<RegistryState>.fromOpaque(UnsafeRawPointer(bitPattern: address)!).takeUnretainedValue()
            guard let host = state.host else { return FLOW_ERROR_REVOKED }
            do throws(ModuleError) {
                try host.register(capability, id) { lifetime throws(ModuleError) in try add(host, id, schemes, vtable, lifetime) }
                return FLOW_OK
            } catch {
                HostState.set(failure, error.message)
                return error.code.rawValue
            }
        }
    }
}

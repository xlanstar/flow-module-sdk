import Darwin
import FlowModuleABI

/// A third-party module (`FlowModule` in flow_module.h). Flow makes it once per process through the entry point, then
/// activates and deactivates it on the main thread; when the module is retired, Flow releases it on any thread, after
/// every factory, object, and reference made from it is gone, so its `deinit` frees what it holds.
public protocol FlowModule: AnyObject {
    /// The capabilities the module uses; only those Flow also lists can be registered.
    static var uses: Set<Capability> { get }
    /// From the entry point, on the main thread, once per process. Throw `ModuleError` with `.incompatible` if `host`
    /// lacks a capability the module needs.
    @MainActor init(host: ModuleHost) throws
    /// Registers everything through `components`. Called again after `deactivate` when re-enabled.
    @MainActor func activate(_ components: ComponentRegistry) throws
    /// Releases module-level state; Flow revokes the registrations.
    @MainActor func deactivate()
}

@MainActor
extension FlowModule {
    public func deactivate() {}
}

/// The entry point of ABI major 0, which a module exports with `@_cdecl("flow_module_v0")`:
///
/// ```swift
/// @_cdecl("flow_module_v0")
/// public func flowModule(host: UnsafeRawPointer?, module: UnsafeMutableRawPointer?, error: UnsafeMutableRawPointer?) -> Int32 {
///     FlowModuleSDK.entry(MyModule.self, host: host, module: module, error: error)
/// }
/// ```
///
/// - Parameters:
///   - host: `const FlowHost *`.
///   - module: `FlowModule *`, filled in.
///   - error: `FlowError *`.
/// - Returns: `FLOW_OK`, or the `FLOW_ERROR_*` the module's `init` threw.
public func entry<Module: FlowModule>(
    _ type: Module.Type,
    host: UnsafeRawPointer?,
    module: UnsafeMutableRawPointer?,
    error: UnsafeMutableRawPointer?
) -> Int32 {
    guard let host, let module else { return FLOW_ERROR_FAILED }
    let flowHost = ModuleHost(copying: host.assumingMemoryBound(to: FlowHost.self))
    // Flow's arguments, used on the main thread they came from.
    nonisolated(unsafe) let output = module.assumingMemoryBound(to: FlowModuleABI.FlowModule.self)
    nonisolated(unsafe) let failure = error?.assumingMemoryBound(to: FlowError.self)
    guard pthread_main_np() != 0 else { return flowHost.fail(failure, ModuleError(.failed, "entry point called off the main thread")) }
    return MainActor.assumeIsolated {
        do {
            try ModuleBridge(Module(host: flowHost), uses: Module.uses, host: flowHost).retainedVTable().write(to: output)
            return FLOW_OK
        } catch {
            return flowHost.fail(failure, error)
        }
    }
}

/// The FlowModule a module's entry point fills in. Flow's `destroy` releases it, and with it the module.
@MainActor
private final class ModuleBridge {
    let module: any FlowModule
    let host: ModuleHost
    /// `FlowModule.uses`: valid while the module is loaded, so never freed, like the image.
    let uses: (list: UnsafePointer<FlowStr>?, count: Int)

    init(_ module: any FlowModule, uses: Set<Capability>, host: ModuleHost) {
        self.module = module
        self.host = host
        let arena = ABIArena()
        self.uses = (arena.copy(uses.map { arena.str($0.rawValue) }), uses.count)
        _ = Unmanaged.passRetained(arena)
    }

    /// The FlowModule, whose `ctx` holds this until `destroy`.
    func retainedVTable() -> FlowModuleABI.FlowModule {
        var flow = FlowModuleABI.FlowModule.empty()
        flow.uses = uses.list
        flow.use_count = UInt32(uses.count)
        flow.ctx = Unmanaged.passRetained(self).toOpaque()
        flow.activate = { ctx, registry, failure in
            guard pthread_main_np() != 0 else { return FLOW_ERROR_FAILED }
            return MainActor.assumeIsolated {
                let bridge = contextObject(ctx, as: ModuleBridge.self)
                guard let registry else { return bridge.host.fail(failure, ModuleError(.failed, "no registry")) }
                do {
                    try bridge.module.activate(ComponentRegistry(FlowComponentRegistry(reading: registry), host: bridge.host))
                    return FLOW_OK
                } catch {
                    return bridge.host.fail(failure, error)
                }
            }
        }
        flow.deactivate = { ctx in
            guard pthread_main_np() != 0 else { return }
            MainActor.assumeIsolated { contextObject(ctx, as: ModuleBridge.self).module.deactivate() }
        }
        flow.destroy = releaseContext
        return flow
    }
}
